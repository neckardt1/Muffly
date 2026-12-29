import Foundation
import Testing
@testable import Muffly

@MainActor
struct LightingControlTests {
    private func state(_ request: LightingRequest = .init(), level: Int = 70, revision: Int = 3,
                       reading: String = "fresh", controlled: Bool = true, rooms: String = "office",
                       recovery: Bool = false, time: String = "07:30") throws -> LightingState {
        let paused = recovery ? #","recovery":{"id":"r","revision":3,"message":"Check the Mini"}"# : ""
        let json = """
        {"id":"\(request.id)","v":1,"ok":true,"state":{"mode":"fixture","revision":\(revision),"controlEnabled":\(controlled),
        "rooms":[{"id":"office","name":"Office"},{"id":"desk","name":"Desk"}],
        "schedule":{"zone":"America/Los_Angeles","roomIds":["office"],"sunrise":{"enabled":true,"start":"\(time)","durationMin":30},
        "sunset":{"enabled":false,"start":"22:00","durationMin":30}},
        "status":{"phase":"scheduled","message":"Waiting","progress":0},
        "lights":[{"id":"\(rooms)","observation":"\(reading)","brightness":\(level),"temperatureSupported":true,
        "minKelvin":2000,"maxKelvin":6500,"kelvin":3200,"observedAt":1798520000000,
        "skipped":[{"phase":"sunset","zone":"America/Los_Angeles","date":"2026-12-28"}],
        "action":{"id":"m1","source":"manual","kind":"sunset","status":"running","progress":0.3,"message":"Fading","startedAt":10,"endAt":20}},
        {"id":"desk","temperatureSupported":false,"brightness":0,"observedAt":100,"skipped":[]}]\(paused)}}
        """
        return try request.response(Data(json.utf8))
    }

    @Test func correlatedManualFramesAreExplicitAndStable() throws {
        let initial = try state()
        let ids = initial.rooms.map(\.id)
        let command = try LightingRequest(.set(brightness: 0, kelvin: 3500), rooms: ids, state: initial)
        let data = try JSONEncoder().encode(command)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(body.keys) == ["op", "id", "v", "revision", "roomIds", "brightness"])
        #expect(body["roomIds"] as? [String] == ids)
        #expect(body["op"] as? String == "setLights")
        #expect(body["brightness"] as? Int == 0)
        let retry = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(command)) as? NSDictionary)
        #expect(retry.isEqual(to: body))
        #expect(throws: LightingFailure.conflict) { try state(command) }
        let result = try state(command, revision: 4)
        #expect(result.lights?.first?.brightness == 70)
        #expect(result.lights?.first?.action?.fading == true)
        #expect(result.lights?.first?.skipped.first?.phase == .sunset)
        let ramp = try LightingRequest(.fade(.sunrise, minutes: 180), rooms: ["desk"], state: initial)
        #expect(ramp.phase == .sunrise)
        #expect(ramp.op == "startRamp" && ramp.durationMin == 180)
        #expect(ramp.id != command.id)
        let stop = try LightingRequest(.cancel, rooms: ["desk"], state: initial)
        #expect(stop.op == "cancelRamp" && stop.durationMin == nil)
    }

    @Test func validateControlsAndCapabilities() throws {
        let initial = try state()
        for ids in [[], ["*"], ["office","office"]] {
            #expect(throws: LightingFailure.invalid) { try LightingRequest(.cancel, rooms: ids, state: initial) }
        }
        for command in [LightingCommand.set(brightness: -1, kelvin: nil), .set(brightness: 101, kelvin: nil),
                        .set(brightness: 45, kelvin: 10000), .fade(.sunset, minutes: 0), .fade(.sunrise, minutes: 181)] {
            #expect(throws: LightingFailure.invalid) { try LightingRequest(command, rooms: ["office"], state: initial) }
        }
        #expect(throws: LightingFailure.invalid) {
            try LightingRequest(.set(brightness: 75, kelvin: 3000), rooms: ["desk"], state: initial)
        }
        #expect(throws: LightingFailure.locked) { try LightingRequest(.cancel, rooms: ["desk"], state: state(controlled: false)) }
        #expect(throws: LightingFailure.protocolError) { try state(level: 156) }
        #expect(throws: LightingFailure.protocolError) { try state(rooms: "typo") }
    }

    @Test func preserveScheduleDraftAcrossOnlyManualChanges() throws {
        let store = LightingStore()
        try store.receive(state(), discard: false)
        store.draft?.sunset.enabled = true
        try store.receive(state(revision: 4), discard: false)
        #expect(store.draft?.sunset.enabled == true)
        #expect(store.confirmed?.revision == 4)
        #expect(throws: LightingFailure.conflict) { try store.receive(state(revision: 5, time: "08:00"), discard: false) }
        #expect(store.confirmed?.revision == 4)
    }

    @Test func readingsAndWriteUncertainty() throws {
        for status in ["fresh","pending","stale","unavailable"] {
            let reply = try state(reading: status)
            #expect(reply.lights?.first?.current == (status == "fresh"))
            #expect(reply.lights?.last?.current == false)
        }
        let read = LightingRequest()
        let unknown = Data(#"{"v":1,"id":"\#(read.id)","ok":false,"error":{"code":"unknown"}}"#.utf8)
        #expect(throws: LightingFailure.unknown) { try read.response(unknown) }
        let paused = try state(controlled: false, recovery: true)
        #expect(throws: LightingFailure.locked) {
            try LightingRequest(.cancel, rooms: ["office"], state: state(recovery: true))
        }
        let write = try LightingRequest(.fade(.sunset, minutes: 10), rooms: ["office"], state: state())
        #expect(throws: LightingFailure.unknown) { try state(write, revision: 4, recovery: true) }
        #expect(paused.recovery?.message == "Check the Mini")
        let store = LightingStore()
        try store.receive(paused, discard: false)
        #expect(!store.canSave && !store.canControl)
        #expect(store.problem == nil)
    }
}
