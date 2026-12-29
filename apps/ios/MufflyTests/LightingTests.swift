import Foundation
import Testing
@testable import Muffly

@MainActor struct LightingTests {
    private let baseline = LightingSchedule(
        zone: "America/Los_Angeles", roomIds: [],
        sunrise: .init(enabled: false, start: "07:30", durationMin: 30),
        sunset: .init(enabled: false, start: "22:00", durationMin: 30)
    )
    private let rooms = [LightingState.Room(id: "office", name: "Office")]

    @Test func clockPreservesMiniWallTime() {
        var fade = baseline.sunrise
        #expect(fade.clock.timeIntervalSinceReferenceDate == 450 * 60)
        fade.clock = Date(timeIntervalSinceReferenceDate: 120 * 60)
        #expect(fade.start == "02:00")
        fade.clock = Date(timeIntervalSinceReferenceDate: -60)
        #expect(fade.start == "23:59")
        for start in ["24:00", "8:00", "03:60", "wrong"] {
            fade.start = start
            #expect(fade.minutes == nil)
        }
    }

    @Test func requiresExplicitLightsAndRespectsLock() {
        var s = baseline
        #expect(s.problem(rooms: rooms, controlEnabled: false) == nil)
        s.sunrise.enabled = true
        #expect(s.problem(rooms: rooms, controlEnabled: true) != nil)
        for ids in [["other"], ["office", "office"]] {
            s.roomIds = ids
            #expect(s.problem(rooms: rooms, controlEnabled: true) != nil)
        }
        s.roomIds = ["office"]
        #expect(s.problem(rooms: rooms, controlEnabled: true) == nil)
        #expect(s.problem(rooms: rooms, controlEnabled: false) != nil)
        for duration in [0, 1, 180, 181] {
            s.sunrise.durationMin = duration
            #expect((s.problem(rooms: rooms, controlEnabled: true) == nil) == (1...180).contains(duration))
        }
    }

    @Test func overlappingFadesAcrossMidnight() {
        var s = baseline
        s.roomIds = ["office"]
        s.sunrise = .init(enabled: true, start: "00:10", durationMin: 10)
        s.sunset = .init(enabled: true, start: "23:40", durationMin: 30)
        #expect(s.problem(rooms: rooms, controlEnabled: true) == nil)
        s.sunset.durationMin = 31
        #expect(s.problem(rooms: rooms, controlEnabled: true) != nil)
        s.sunset.start = "00:10"
        #expect(s.problem(rooms: rooms, controlEnabled: true) != nil)
        s.sunset.start = "00:19"
        #expect(s.problem(rooms: rooms, controlEnabled: true) != nil)
        s.sunset.enabled = false
        #expect(s.problem(rooms: rooms, controlEnabled: true) == nil)
    }

    private func reply(_ request: LightingRequest, revision: Int = 1, progress: Double = 0) throws -> Data {
        let schedule = String(decoding: try JSONEncoder().encode(baseline), as: UTF8.self)
        return Data("""
        {"v":1,"id":"\(request.id)","ok":true,"state":{"revision":\(revision),"mode":"fixture","controlEnabled":true,
        "rooms":[{"id":"office","name":"Office"}],"schedule":\(schedule),
        "status":{"phase":"idle","progress":\(progress),"message":"No routines enabled"}}}
        """.utf8)
    }

    @Test func boundedCorrelatedRequestsAndNoFalseSuccess() throws {
        let read = LightingRequest()
        let request = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(read)) as? [String: Any])
        #expect(Set(request.keys) == ["op", "id", "v"])
        #expect(request["op"] as? String == "getState")
        let data = try reply(read)
        #expect(try read.response(data).schedule == baseline)
        #expect(throws: LightingFailure.protocolError) { try LightingRequest().response(data) }
        #expect(throws: LightingFailure.protocolError) { try read.response(reply(read, progress: 2)) }
        #expect(throws: LightingFailure.protocolError) {
            try read.response(data + Data(repeating: 32, count: LightingRequest.limit))
        }
        let save = LightingRequest(revision: 1, schedule: baseline)
        #expect(try save.response(reply(save, revision: 2)).revision == 2)
        #expect(throws: LightingFailure.conflict) { try save.response(reply(save)) }
        let rejected = Data(#"{"v":1,"id":"\#(save.id)","ok":false,"error":{"code":"locked"}}"#.utf8)
        #expect(throws: LightingFailure.locked) { try save.response(rejected) }
    }

    @Test func dailyOnlyMiniCannotReceiveManualRequests() throws {
        let read = LightingRequest()
        let old = try read.response(reply(read))
        #expect(old.controlEnabled && old.lights == nil)
        let store = LightingStore()
        try store.receive(old, discard: false)
        #expect(!store.canControl)
        #expect(store.draft == baseline)
        for command in [LightingCommand.set(brightness: 35, kelvin: nil), .fade(.sunrise, minutes: 10), .cancel] {
            #expect(throws: LightingFailure.invalid) {
                try LightingRequest(command, rooms: ["office"], state: old)
            }
        }
    }

    @Test func refreshPreservesDraftAndDetectsConflict() throws {
        let store = LightingStore()
        let read = LightingRequest()
        let initial = try read.response(reply(read))
        try store.receive(initial, discard: false)
        store.draft?.roomIds = ["office"]
        try store.receive(initial, discard: false)
        #expect(store.draft?.roomIds == ["office"])
        let newer = try read.response(reply(read, revision: 2))
        #expect(throws: LightingFailure.conflict) { try store.receive(newer, discard: false) }
        #expect(store.confirmed == initial)
        #expect(store.draft?.roomIds == ["office"])
        try store.receive(newer, discard: true)
        #expect(store.confirmed == newer)
        #expect(!store.changed)
        #expect(!store.canSave)
    }

    @Test func uncertainSaveAndRecoveryRequireLocalReview() throws {
        let save = LightingRequest(revision: 1, schedule: baseline)
        let error = Data(#"{"v":1,"id":"\#(save.id)","ok":false,"error":{"code":"unknown"}}"#.utf8)
        #expect(throws: LightingFailure.unknown) { try save.response(error) }
        let read = LightingRequest()
        let paused = String(decoding: try reply(read, revision: 2), as: UTF8.self)
            .replacingOccurrences(of: #""controlEnabled":true"#, with: """
            "controlEnabled":false,"recovery":{"id":"\(save.id)","revision":2,"message":"Review the Mini"}
            """)
        let state = try read.response(Data(paused.utf8))
        #expect(state.recovery?.id == save.id)
        #expect(state.recovery?.revision == 2)
        #expect(state.recovery?.message == "Review the Mini")
        let uncertainReply = paused.replacingOccurrences(of: read.id, with: save.id)
        #expect(throws: LightingFailure.unknown) { try save.response(Data(uncertainReply.utf8)) }

        let store = LightingStore()
        try store.receive(read.response(reply(read)), discard: true)
        store.draft?.roomIds = ["office"]
        try store.receive(state, discard: false)
        #expect(store.paused)
        #expect(!store.canSave)
        #expect(store.draft?.roomIds == ["office"])
        store.draft?.sunset.enabled = true
        #expect(store.problem == nil)
        try store.receive(read.response(reply(read, revision: 3)), discard: true)
        #expect(!store.paused)
        #expect(!store.changed)
    }

    @Test func observationsRequireReportedActivity() throws {
        let store = LightingStore()
        let read = LightingRequest()
        let idle = try read.response(reply(read))
        try store.receive(idle, discard: false)
        #expect(store.lastActivity == nil)
        let sunset = LightingState(revision: 2, mode: .fixture, controlEnabled: true, rooms: rooms,
                                   schedule: baseline, status: .init(phase: .sunset, progress: 0.4, message: "Fading"))
        try store.receive(sunset, discard: false)
        #expect(store.lastActivity?.title == "Sunset")
        let observed = store.lastActivity?.date
        try store.receive(idle, discard: true)
        #expect(store.lastActivity?.date == observed)
    }

    @Test func pairingIsPrivatePerAccount() throws {
        let a = UUID(), b = UUID()
        defer {
            try? LightingIdentity.forget(for: a)
            try? LightingIdentity.forget(for: b)
        }
        let first = try LightingIdentity.load(for: a)
        #expect(try first.phoneID == LightingIdentity.load(for: a).phoneID)
        #expect(try first.phoneID != LightingIdentity.load(for: b).phoneID)
        #expect(try first.phoneID.count == 64)
        try LightingIdentity.forget(for: a)
        #expect(try first.phoneID != LightingIdentity.load(for: a).phoneID)
        #expect(throws: LightingFailure.pairing) { try LightingPeer.address("bad ticket") }
        #expect(throws: LightingFailure.pairing) { try LightingPeer.address(String(repeating: "a", count: 4097)) }
    }
}
