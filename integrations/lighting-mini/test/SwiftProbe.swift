// Standalone cross-binding test. Only run against the disposable server started by swift-probe.js.
import Foundation
import IrohLib

@main struct SwiftProbe {
    static func main() async throws {
        umask(0o077)
        let builder = EndpointBuilder()
        builder.applyMinimal()
        builder.relayMode(mode: .disabled())
        try builder.bindAddr(addr: "127.0.0.1:0")
        try builder.bindAddr(addr: "[::1]:0")
        let endpoint = try await builder.bind()
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        let phone = endpoint.id().toBytes().map { String(format: "%02x", $0) }.joined()
        try Data(phone.utf8).write(to: dir.appendingPathComponent("phone-id.txt"), options: .withoutOverwriting)
        let raw = try Data(contentsOf: dir.appendingPathComponent("endpoint.json"))
        let detail = try JSONSerialization.jsonObject(with: raw) as! [String: Any]
        precondition(detail["mode"] as? String == "fixture")
        let addr = try EndpointTicket.fromString(str: detail["ticket"] as! String).endpointAddr()
        let connection = try await endpoint.connect(addr: addr, alpn: Data("muffin-lighting/1".utf8))
        precondition(connection.remoteId().toBytes() == addr.id().toBytes())
        func call(_ body: [String: Any]) async throws -> [String: Any] {
            let stream = try await connection.openBi()
            let send = stream.send()
            try await send.writeAll(buf: JSONSerialization.data(withJSONObject: body))
            try await send.finish()
            let data = try await stream.recv().readToEnd(sizeLimit: 65536)
            let reply = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition(reply["ok"] as? Bool == true && reply["id"] as? String == body["id"] as? String)
            return reply["state"] as! [String: Any]
        }
        let initial = try await call(["v":1,"id":"swift-1","op":"getState"])
        precondition(initial["mode"] as? String == "fixture" && initial["revision"] as? Int == 0)
        var schedule = initial["schedule"] as! [String: Any]
        schedule["roomIds"] = ["office"]
        schedule["sunrise"] = ["start":"06:45","enabled":true,"durationMin":25]
        let update = try await call(["v":1,"id":"swift-2","op":"setSchedule","revision":0,"schedule":schedule])
        precondition(update["revision"] as? Int == 1)
        let verify = try await call(["v":1,"id":"swift-3","op":"getState"])
        precondition(NSDictionary(dictionary: verify["schedule"] as! [String:Any]).isEqual(to: schedule))
        // Assert the manual wire schema with a separate Swift encoder.
        let rooms = (initial["rooms"] as! [[String: Any]]).map { $0["id"] as! String }
        let set = try await call(["v":1,"id":"swift-4","op":"setLights","revision":1,
                                  "roomIds":rooms,"brightness":65,"kelvin":3200])
        precondition(set["revision"] as? Int == 2)
        let ramp = try await call(["v":1,"id":"swift-5","op":"startRamp","revision":2,
                                   "roomIds":["office"],"phase":"sunrise","durationMin":30])
        func office(_ state: [String: Any]) -> [String: Any] {
            (state["lights"] as! [[String: Any]]).first { $0["id"] as? String == "office" }!
        }
        let action = office(ramp)["action"] as! [String: Any]
        precondition(action["kind"] as? String == "sunrise" && action["source"] as? String == "manual")
        let cancelled = try await call(["v":1,"id":"swift-6","op":"cancelRamp","revision":3,"roomIds":["office"]])
        precondition((office(cancelled)["action"] as! [String: Any])["status"] as? String == "cancelled")
        precondition((office(cancelled)["skipped"] as! [[String:Any]]).first?["phase"] as? String == "sunrise")
        print("Swift control frames set all lights, started one ramp and cancelled it")
        try connection.close(errorCode: 0, reason: Data())
        try await endpoint.close()
        print("Swift → Node Iroh v2 verified pinned peer and independent streams (read, save, read)")
    }
}
