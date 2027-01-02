#if DEBUG
import CryptoKit
import Foundation
import os
import Photos
import Testing
import UIKit
@testable import Muffly

private final class CustodyWire: URLProtocol, SyntheticCustodyTransport {
    typealias Object = [String: Any]
    struct State: @unchecked Sendable {
        var owner = "", batch = ""
        var revision = UUID().uuidString.lowercased()
        var lock: String?
        var frames = [Object]()
        var requests = [Object]()
        var downloads = [String]()
        var jpeg = Data()
        var lose: String?
        var corrupt = false
        var swapped = false
        var headers = [String:String]()
        var objects = [String:Data]()
        var holdRAW = false

        mutating func respond(_ request: URLRequest, body: Data) throws -> (Int, Data) {
            func json(_ value: Any) throws -> (Int, Data) {
                (200, try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed))
            }
            guard request.url?.host == "custody.invalid", request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
                  let url = request.url else { return (403, Data()) }
            if request.httpMethod == "GET" {
                downloads.append(url.path)
                if url.path.contains("/raw/") {
                    guard let data = objects[url.path] else { throw URLError(.notConnectedToInternet) }
                    return (200, data)
                }
                var bytes = jpeg
                if corrupt { bytes[bytes.endIndex - 1] ^= 1 }
                return (200, bytes)
            }
            let args = try JSONSerialization.jsonObject(with: body) as! Object
            let op = url.lastPathComponent
            requests.append(["op":op,"args":args])
            if op == "photo_begin_retained_v1" {
                owner = args["p_owner"] as! String
                batch = args["p_batch"] as! String
                if !frames.isEmpty { return try json(batch) }
                for (part, group) in (args["p_parts"] as! [Object]).enumerated() {
                    for (slot, original) in (group["frames"] as! [Object]).enumerated() {
                        let parent = group["job"] as! String
                        let number = frames.count + 1
                        let id = UUID().uuidString.lowercased()
                        var row: Object = ["parent":parent,"slot":slot,"frame":number,"part":part,
                            "preview":"\(owner)/\(parent)/preview/\(slot).jpg", "registered_complete":false,
                            "stage":number == 3 ? "rejected" : "ready","source":number == 3 ? "card_only" : "stored"]
                        for key in ["review","edit","edition","result_sha256","decision","attempt","write","receipt","result","raw","parts"] {
                            row[key] = NSNull()
                        }
                        if number != 3 {
                            row["edit"] = id
                            row["edition"] = 1
                            row["raw"] = "\(owner)/\(id)/raw/0.\(original["format"] as! String)"
                            row["result_sha256"] = SHA256.hash(data: jpeg).map { String(format: "%02x",$0) }.joined()
                            row["review"] = "\(owner)/\(id)/review-1.jpg"
                        }
                        frames.append(row.merging(original) { a,_ in a })
                    }
                }
                return try json(batch)
            }
            guard (args["p_owner"] as? String) == owner else { return (403, Data()) }
            if op == "photo_history_v1" { return try json([["batch":batch]]) }
            guard (args["p_batch"] as? String) == batch else { return (403, Data()) }
            if op == "photo_retained_v1" {
                let answer: Object = ["owner":swapped ? UUID().uuidString : owner,"batch":batch,"revision":revision,
                    "phase":"ready","can_delete":false,"frames":frames,"lock":lock as Any]
                return try json(answer)
            }
            if op == "photo_lock_v1" {
                guard (args["p_revision"] as? String) == revision else { return (409,Data()) }
                lock = lock ?? UUID().uuidString.lowercased()
                for (index, decision) in (args["p_decisions"] as! [Object]).enumerated() {
                    frames[index]["decision"] = decision["decision"]
                    if decision["decision"] as? String == "save" {
                        let edit = frames[index]["edit"] as! String
                        frames[index]["result"] = "\(owner)/\(edit)/result-1.jpg"
                    }
                }
                if lose == "lock" { lose = nil; throw URLError(.timedOut) }
                return try json(lock!)
            }
            guard op == "photo_export_v1", args["p_lock"] as? String == lock else { return (403,Data()) }
            let i = (args["p_frame"] as! Int) - 1
            let action = args["p_action"] as! String
            let nonce = args["p_attempt"] as! String
            if action == "start", let previous = frames[i]["attempt"] as? String,
               frames[i]["write"] as? String != "failed" {
                guard nonce == previous else { return (409,Data()) }
                return try json(["attempt":nonce,"state":"writing","dispatch":false,"receipt":NSNull()] as Object)
            }
            let state = action == "start" ? "writing" : action
            frames[i]["attempt"] = nonce
            frames[i]["write"] = state
            frames[i]["receipt"] = args["p_receipt"]
            if lose == action { lose = nil; throw URLError(.timedOut) }
            return try json(["attempt":nonce,"state":state,"dispatch":action=="start","receipt":args["p_receipt"]!] as Object)
        }
    }

    static let state = OSAllocatedUnfairLock(initialState: State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 8192)
                while stream.hasBytesAvailable {
                    let count = stream.read(&bytes, maxLength: bytes.count)
                    if count <= 0 { break }
                    data.append(contentsOf: bytes.prefix(count))
                }
            }
            let (code, body) = try Self.state.withLock { [request, data] in try $0.respond(request,body:data) }
            if request.url?.path.contains("/raw/") == true, Self.state.withLock({ $0.holdRAW }) { return }
            var headers = ["Content-Type": request.httpMethod=="GET" ? "image/jpeg" : "application/json"]
            if request.url?.path.contains("/raw/") == true { headers["Content-Type"] = "application/octet-stream" }
            if request.httpMethod == "GET" { headers.merge(Self.state.withLock { $0.headers }) { _,new in new } }
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}

@MainActor
private final class SyntheticDestination: PhotoDestination {
    var denied = false, fail = false, ambiguous = false, calls = 0
    var afterWrite: () -> Void = {}
    func prepare() async throws {
        if denied { throw PhotoLibrary.AccessDenied() }
    }
    func save(_ image: URL, capturedAt: Date?) async throws {
        calls += 1
        guard try Data(contentsOf: image) == CustodyWire.state.withLock({ $0.jpeg }) else {
            throw CameraSelection.Failure.unexpectedResult
        }
        if fail { throw NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.notEnoughSpace.rawValue) }
        if ambiguous { throw CancellationError() }
        afterWrite()
    }
}

@Suite(.serialized)
@MainActor
struct RetainedCameraTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let owner = UUID()
    private let wire = CustodyWire.state
    private let library = SyntheticDestination()
    private final class Session { var active = true }
    private let session = Session()

    private func open(_ directory: URL? = nil) throws -> (ImportHistory, SupabasePhotoService, RetainedCameraClient) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CustodyWire.self]
        let server = SupabasePhotoService(userID: owner, session: URLSession(configuration: config), token: { _ in "synthetic" })
        let db = try ImportHistory(root: directory ?? root, owner: owner)
        return (db,server,try RetainedCameraClient(history: db, service: server) { session.active })
    }

    private func copied() async throws -> (ImportHistory, RetainedCameraClient, RetainedSnapshot) {
        let (db,server,client) = try open()
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width:48,height:32)).jpegData(withCompressionQuality:0.8) { c in
            UIColor.systemGreen.setFill()
            c.fill(CGRect(x:0,y:0,width:48,height:32))
        }
        wire.withLock { $0 = CustodyWire.State(jpeg: jpeg) }
        let card = root.appendingPathComponent("card")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        for index in 0..<3 {
            try Data(repeating:UInt8(65+index), count:123).write(to: card.appendingPathComponent("IMG\(index).ARW"))
        }
        let pipeline = CameraImport(service: server, destination:nil, history:db)
        pipeline.requireSelection = true
        let progress = try await pipeline.run(source: FolderSource(directory:card), copyOnly:true) { _ in }
        try #require(progress.copied == 3 && progress.safeToUnplug)
        let batch = try #require(try await db.archive().batches.first?.id)
        try await client.register(batch)
        return (db,client,try await client.snapshot(batch))
    }

    private func lock(_ client: RetainedCameraClient,_ review: RetainedSnapshot) async throws -> RetainedSnapshot {
        try await client.lock(review, choices:[1:.save,2:.save,3:.reject])
    }

    @Test func cameraToLockToPartialSavesAndNewInstallation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (db,client,review) = try await copied()
        let batch = review.batch
        for index in 1...3 { _ = try await client.review(review,frame:index) }
        await #expect(throws: CameraSelection.Failure.self) {
            try await client.lock(review,choices:[1:.save,2:.reject])
        }
        await #expect(throws: CameraSelection.Failure.self) {
            try await client.lock(review,choices:[1:.save,2:.reject,3:.save])
        }
        await #expect(throws: CameraSelection.Failure.self) { try await client.export(batch,frame:1,to:library) }
        #expect(wire.withLock { $0.downloads.allSatisfy { !$0.contains("result") } })
        wire.withLock { $0.lose = "lock" }
        await #expect(throws: (any Error).self) { try await lock(client,review) }
        let reopened = try open().2
        let locked = try await lock(reopened,review)
        #expect(locked.frames.map(\.decision) == [.save,.save,.reject])
        #expect(try await reopened.export(batch,frame:3,to:library) == .rejected)
        let good = wire.withLock { $0.frames[0]["result"] as! String }
        wire.withLock { $0.frames[0]["result"] = good.replacingOccurrences(of:"-1.jpg",with:".jpg") }
        await #expect(throws: CameraSelection.Failure.self) { try await reopened.export(batch,frame:1,to:library) }
        wire.withLock { $0.frames[0]["result"] = good }
        #expect(wire.withLock { $0.downloads.count } == 3)
        library.denied = true
        await #expect(throws: PhotoLibrary.AccessDenied.self) { try await reopened.export(batch,frame:1,to:library) }
        #expect(try await db.retainedWrite(batch,1) == nil)
        library.denied = false
        wire.withLock { $0.corrupt = true }
        await #expect(throws: CameraSelection.Failure.self) { try await reopened.export(batch,frame:1,to:library) }
        #expect(try await db.retainedWrite(batch,1) == nil)
        wire.withLock { $0.corrupt = false; $0.lose = "saved" }
        await #expect(throws: (any Error).self) { try await reopened.export(batch,frame:1,to:library) }
        #expect(try await db.retainedWrite(batch,1)?.receipt != nil)
        #expect(try await open().2.export(batch,frame:1,to:library) == .saved)
        #expect(library.calls == 1)
        library.fail = true
        #expect(try await reopened.export(batch,frame:2,to:library) == .failed)
        #expect(try await open().2.export(batch,frame:2,to:library) == .failed)
        #expect(library.calls == 2)
        library.fail = false
        #expect(try await reopened.export(batch,frame:2,to:library,retryFailure:true) == .saved)
        #expect(library.calls == 3)
        #expect(try await db.cameraInventory(batch).complete)
        let fresh = try open(root.appendingPathComponent("reinstalled")).2
        let folder = root.appendingPathComponent("reconnected")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        for i in 0..<3 {
            let original = root.appendingPathComponent("card/IMG\(i).ARW")
            try FileManager.default.copyItem(at:original,to:folder.appendingPathComponent("renamed-\(i).ARW"))
        }
        try Data(repeating: 1, count: 123).write(to:folder.appendingPathComponent("IMG0.ARW"))
        let source = FolderSource(directory:folder)
        defer { source.disconnect() }
        let files = try await source.connect().files
        let matches = try await fresh.reconnect(files,on:source)
        #expect(matches.count == 3)
        #expect(files.first(where: { $0.name == "IMG0.ARW" }).map { matches[$0.id] == nil } == true)
        let recovered = matches.values.flatMap { $0 }.sorted { $0.frame.frame < $1.frame.frame }
        #expect(recovered.map(\.frame.write) == [.saved,.saved,nil])
        #expect(recovered.last?.frame.decision == .reject)
        #expect(wire.withLock { $0.requests.filter { $0["op"] as? String == "photo_history_v1" }.count } == 1)
        #expect(try await fresh.export(batch,frame:1,to:library) == .saved && library.calls == 3)
        let body = try wire.withLock { try JSONSerialization.data(withJSONObject:$0.requests) }
        #expect(!String(decoding:body,as:UTF8.self).contains("IMG"))
        Attachment.record(body,named:"synthetic-retained-rpcs.json")
    }

    @Test func reinstallRecoversPartialCardWithoutLegacyJobsOrDuplicateWrites() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (_,client,review) = try await copied()
        let batch = review.batch
        _ = try await lock(client,review)
        #expect(try await client.export(batch,frame:1,to:library) == .saved)
        let fresh = root.appendingPathComponent("fresh")
        let (journal,_,newPhone) = try open(fresh)
        let card = root.appendingPathComponent("renamed")
        try FileManager.default.createDirectory(at:card,withIntermediateDirectories:true)
        let digest = review.frames[1].identity.sha256
        let original = try #require((0..<3).map { Data(repeating:UInt8(65+$0), count:123) }.first {
            SHA256.hash(data:$0).map { String(format:"%02x",$0) }.joined() == digest
        })
        let renamed = card.appendingPathComponent("different.ARW")
        try original.write(to:renamed)
        let source = FolderSource(directory:card)
        defer { source.disconnect() }
        let files = try await source.connect().files
        let matches = try await newPhone.reconnect(files,on:source)
        #expect(try await newPhone.recoveryQueue(batch).map(\.next) == [.saved,.recover,.rejected])
        await #expect(throws:CameraSelection.Failure.self) {
            try await newPhone.export(batch,frame:2,to:library)
        }
        // A fresh install has only the remote receipt for frame one. Losing
        // that fact in a later server response must never enable another save.
        let previous = wire.withLock { $0.frames }
        wire.withLock {
            for key in ["write","attempt","receipt"] { $0.frames[0][key] = NSNull() }
        }
        await #expect(throws:CameraSelection.Failure.self) {
            try await open(fresh).2.export(batch,frame:1,to:library)
        }
        wire.withLock { $0.frames = previous }
        do {
            try await newPhone.restore(batch,files:files,matches:matches,on:source,capacity:{ _ in 12 })
            Issue.record("Missing space must leave all files untouched")
        } catch ImportFailure.storage(let needed, let free) {
            #expect(needed == 123 && free == 12)
        }
        // Change the bytes under the same mount after the digest pass.
        try Data(repeating:0,count:123).write(to:renamed,options:.atomic)
        await #expect(throws:CameraSelection.Failure.self) {
            try await newPhone.restore(batch,files:files,matches:matches,on:source)
        }
        #expect(try await newPhone.recoveryQueue(batch).allSatisfy { !$0.verified })
        try original.write(to:renamed,options:.atomic)
        try await newPhone.restore(batch,files:files,matches:matches,on:source)
        let restarted = try open(fresh).2
        let queue = try await restarted.recoveryQueue(batch)
        #expect(queue.map(\.next) == [.saved,.confirmSave,.rejected])
        #expect(queue.map(\.verified) == [false,true,false])
        #expect(try await journal.pending().isEmpty)
        #expect(try await journal.processed().isEmpty)
        try await restarted.restore(batch,files:files,matches:matches,on:source,capacity:{ _ in 0 })
        let slot = RetainedRecovery(review).slots[1]
        let copies = slot.path(journal.directory,batch:batch).appendingPathExtension("repairs")
        let stored = try FileManager.default.contentsOfDirectory(at:copies,includingPropertiesForKeys:nil)
        try #require(stored.count == 1)
        try Data(repeating:0,count:123).write(to:stored[0],options:.atomic)
        await #expect(throws:CameraSelection.Failure.self) {
            try await restarted.export(batch,frame:2,to:library)
        }
        #expect(try await restarted.recoveryQueue(batch)[1].next == .recover)
        try await restarted.restore(batch,files:files,matches:matches,on:source)
        #expect(try FileManager.default.contentsOfDirectory(atPath:copies.path).count == 2)
        #expect(try Data(contentsOf:stored[0]).first == 0)
        wire.withLock { $0.frames[1]["sha256"] = String(repeating:"f",count:64) }
        await #expect(throws:CameraSelection.Failure.self) {
            try await restarted.export(batch,frame:2,to:library)
        }
        wire.withLock { $0.frames[1]["sha256"] = digest }
        #expect(try await restarted.export(batch,frame:1,to:library) == .saved)
        #expect(try await restarted.export(batch,frame:3,to:library) == .rejected)
        #expect(library.calls == 1)
        wire.withLock { $0.lose = "saved" }
        let confirmation = try await restarted.snapshot(batch)
        await #expect(throws:(any Error).self) {
            try await restarted.export(batch,frame:2,to:library,confirmingMissingReceipt:confirmation)
        }
        let afterLoss = try open(fresh).2
        let receipt = wire.withLock { $0.frames[1]["receipt"] as! String }
        wire.withLock { $0.frames[1]["receipt"] = UUID().uuidString }
        await #expect(throws:CameraSelection.Failure.self) { try await afterLoss.recoveryQueue(batch) }
        wire.withLock { $0.frames[1]["receipt"] = receipt }
        #expect(try await afterLoss.export(batch,frame:2,to:library) == .saved)
        #expect(try await afterLoss.recoveryQueue(batch).map(\.next) == [.saved,.saved,.rejected])
        #expect(try await journal.retainedWrite(batch,2)?.receipt != nil)
        #expect(library.calls == 2)
        #expect(try Data(contentsOf:renamed) == original)
    }

    @Test func reinstallBeforeLockRequiresAllOriginalsAndPreservesUnknownWrite() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (_,_,review) = try await copied()
        let batch = review.batch
        let source = FolderSource(directory:root.appendingPathComponent("card"))
        defer { source.disconnect() }
        let files = try await source.connect().files
        let folder = root.appendingPathComponent("new")
        let newPhone = try open(folder).2
        let matches = try await newPhone.reconnect(files,on:source)
        try await newPhone.restore(batch,files:Array(files.prefix(2)),matches:matches,on:source)
        await #expect(throws:CameraSelection.Failure.self) { try await lock(newPhone,review) }
        #expect(wire.withLock { $0.lock == nil })
        session.active = false
        await #expect(throws:CameraSelection.Failure.self) {
            try await newPhone.restore(batch,files:files,matches:matches,on:source)
        }
        session.active = true
        try await newPhone.restore(batch,files:files,matches:matches,on:source)
        #expect(try await newPhone.recoveryQueue(batch).allSatisfy { $0.verified && $0.next == .review })
        let locked = try await lock(newPhone,review)
        library.afterWrite = { session.active = false }
        await #expect(throws:CameraSelection.Failure.self) {
            try await newPhone.export(batch,frame:2,to:library,confirmingMissingReceipt:locked)
        }
        session.active = true
        let restarted = try open(folder).2
        #expect(try await restarted.recoveryQueue(batch)[1].next == .acknowledge)
        #expect(try await restarted.export(batch,frame:2,to:library) == .saved)
        #expect(library.calls == 1)
        library.afterWrite = {}
        library.ambiguous = true
        #expect(try await newPhone.export(batch,frame:1,to:library,confirmingMissingReceipt:locked) == .checkPhotos)
        let third = try open(root.appendingPathComponent("third")).2
        try await third.restore(batch,files:files,matches:matches,on:source)
        #expect(try await third.recoveryQueue(batch).map(\.next) == [.checkPhotos,.saved,.rejected])
        let before = wire.withLock { $0.requests.filter { $0["op"] as? String == "photo_export_v1" }.count }
        #expect(try await third.export(batch,frame:1,to:library,retryFailure:true,confirmingMissingReceipt:locked) == .checkPhotos)
        #expect(try await newPhone.export(batch,frame:1,to:library,retryFailure:true,confirmingMissingReceipt:locked) == .checkPhotos)
        #expect(wire.withLock { $0.requests.filter { $0["op"] as? String == "photo_export_v1" }.count } == before)
        #expect(library.calls == 2)
    }

    @Test func privateRestoreRequiresAnOptInAndExactObject() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (_,client,review) = try await copied()
        let batch = review.batch
        let locked = try await lock(client,review)
        let folder = root.appendingPathComponent("recover")
        let (journal,_,fresh) = try open(folder)
        let path = try #require(locked.frames[0].raw)
        let route = "/storage/v1/object/authenticated/photos/" + path
        let digest = locked.frames[0].identity.sha256
        let bytes = try #require((65...67).map { Data(repeating:UInt8($0),count:123) }.first {
            SHA256.hash(data:$0).map { String(format:"%02x",$0) }.joined() == digest
        })
        #expect(try await fresh.recoveryQueue(batch).allSatisfy { !$0.verified })
        await #expect(throws:(any Error).self) { try await client.restoreStored(batch,frame:1) }
        await #expect(throws:CameraSelection.Failure.self) { try await fresh.restoreStored(batch,frame:3) }
        await #expect(throws:CameraSelection.Failure.self) { try await fresh.restoreStored(batch,frame:Int.min) }
        for name in ["../" + path, path + ".part0", path + "?x", path + "/0",
                     path.replacingOccurrences(of:owner.uuidString.lowercased(),with:UUID().uuidString.lowercased())] {
            wire.withLock { $0.frames[0]["raw"] = name }
            await #expect(throws:CameraSelection.Failure.self) { try await fresh.restoreStored(batch,frame:1) }
        }
        wire.withLock { $0.frames[0]["raw"] = path; $0.frames[0]["parts"] = [digest] }
        await #expect(throws:CameraSelection.Failure.self) { try await fresh.restoreStored(batch,frame:1) }
        wire.withLock { $0.frames[0]["parts"] = NSNull() }
        do {
            try await fresh.restoreStored(batch,frame:1,capacity:{ _ in 122 })
            Issue.record("Missing space should stop the GET")
        } catch ImportFailure.storage(let need,let free) { #expect(need == 123 && free == 122) }
        #expect(wire.withLock { $0.downloads.isEmpty })
        wire.withLock { $0.objects[route] = bytes; $0.holdRAW = true }
        let interrupted = Task { try await fresh.restoreStored(batch,frame:1) }
        for _ in 0..<200 where wire.withLock({ $0.downloads.isEmpty }) {
            try await Task.sleep(for:.milliseconds(5))
        }
        interrupted.cancel()
        await #expect(throws:CancellationError.self) { try await interrupted.value }
        #expect(wire.withLock { $0.downloads } == [route])
        #expect(try await fresh.recoveryQueue(batch)[0].verified == false)
        wire.withLock { $0.holdRAW = false }
        for bad in [Data(bytes.dropLast()),Data(repeating:0,count:123),bytes+Data([1])] {
            wire.withLock { $0.objects[route] = bad }
            await #expect(throws:(any Error).self) { try await fresh.restoreStored(batch,frame:1) }
        }
        wire.withLock { $0.objects[route] = bytes; $0.headers = ["Content-Type":"image/jpeg"] }
        await #expect(throws:PhotoServiceError.self) { try await fresh.restoreStored(batch,frame:1) }
        #expect(try await fresh.recoveryQueue(batch)[0].next == .recover)
        wire.withLock { $0.headers = [:] }
        try await fresh.restoreStored(batch,frame:1)
        let count = wire.withLock { $0.downloads.count }
        let reopened = try open(folder).2
        try await reopened.restoreStored(batch,frame:1,capacity:{ _ in 0 })
        #expect(try await reopened.recoveryQueue(batch).map(\.verified) == [true,false,false])
        #expect(try await journal.pending().isEmpty)
        #expect(try await reopened.export(batch,frame:1,to:library,retryFailure:true) == .checkPhotos)
        await #expect(throws:CameraSelection.Failure.self) {
            try await reopened.export(batch,frame:1,to:library,confirmingMissingReceipt:review)
        }
        #expect(library.calls == 0 && wire.withLock { $0.downloads.count } == count)
        wire.withLock { $0.lose = "start" }
        await #expect(throws:URLError.self) {
            try await reopened.export(batch,frame:1,to:library,confirmingMissingReceipt:locked)
        }
        let afterLoss = try open(folder).2
        #expect(try await afterLoss.export(batch,frame:1,to:library,retryFailure:true,
                                           confirmingMissingReceipt:locked) == .checkPhotos)
        #expect(library.calls == 0)
    }

    @Test func interruptedMultipartRevalidatesPrefixAndWholeOriginal() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (_,client,review) = try await copied()
        let locked = try await lock(client,review)
        let batch = locked.batch
        let path = "/storage/v1/object/authenticated/photos/" + (try #require(locked.frames[0].raw))
        let first = Data(repeating:21,count:RawParts.chunk)
        let last = Data(repeating:31,count:RawParts.singleLimit + 1 - RawParts.chunk)
        func hex(_ hash:SHA256.Digest) -> String { hash.map { String(format:"%02x",$0) }.joined() }
        let parts = [first,last].map { hex(SHA256.hash(data:$0)) }
        var sha = SHA256()
        sha.update(data:first)
        sha.update(data:last)
        let digest = hex(sha.finalize())
        wire.withLock {
            $0.frames[0]["parts"] = parts
            $0.frames[0]["bytes"] = first.count + last.count
            $0.frames[0]["sha256"] = digest
            $0.objects[path + ".part0"] = first
        }
        let dir = root.appendingPathComponent("resume")
        let (history,_,fresh) = try open(dir)
        await #expect(throws:URLError.self) { try await fresh.restoreStored(batch,frame:1) }
        let plan = RetainedRecovery(try await fresh.snapshot(batch))
        let staging = plan.slots[0].path(history.directory,batch:batch).appendingPathExtension("incoming")
        let staged = try #require(FileManager.default.contentsOfDirectory(at:staging,includingPropertiesForKeys:nil).first)
        #expect(try staged.resourceValues(forKeys:[.fileSizeKey]).fileSize == first.count)
        #expect(try await fresh.recoveryQueue(batch)[0].verified == false)
        let restarted = try open(dir).2
        do {
            try await restarted.restoreStored(batch,frame:1,capacity:{ _ in 1 })
            Issue.record("Relaunch should need the last part only")
        } catch ImportFailure.storage(let need,let free) { #expect(need == last.count && free == 1) }
        wire.withLock { $0.objects[path + ".part1"] = last }
        try await restarted.restoreStored(batch,frame:1,capacity:{ _ in Int64(last.count) })
        #expect(try await restarted.recoveryQueue(batch)[0].verified)
        #expect(wire.withLock { $0.downloads } == [path+".part0",path+".part1",path+".part1"])
        // A damaged persisted prefix must be left alone and fetched again.
        let repairDir = root.appendingPathComponent("damaged")
        let (repairDB,_,repair) = try open(repairDir)
        let incoming = plan.slots[0].path(repairDB.directory,batch:batch).appendingPathExtension("incoming")
        try FileManager.default.createDirectory(at:incoming,withIntermediateDirectories:true)
        let damaged = incoming.appendingPathComponent(UUID().uuidString)
        try Data(repeating:0,count:first.count).write(to:damaged,options:.withoutOverwriting)
        try await repair.restoreStored(batch,frame:1)
        #expect(wire.withLock { Array($0.downloads.suffix(2)) } == [path+".part0", path+".part1"])
        #expect(try await repair.recoveryQueue(batch)[0].verified)
        #expect(try Data(contentsOf:damaged,options:.mappedIfSafe).first == 0)
        // A valid list of independently hashed parts cannot replace the
        // registered whole-file digest. Never publish or delete the mismatch.
        wire.withLock { $0.frames[0]["sha256"] = String(repeating:"f",count:64) }
        let other = try open(root.appendingPathComponent("wrong-whole")).2
        await #expect(throws:CameraSelection.Failure.self) { try await other.restoreStored(batch,frame:1) }
        #expect(try await other.recoveryQueue(batch)[0].verified == false)
        #expect(library.calls == 0)
    }

    @Test func editBudgetPrecedesReservationAndDecode() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await copied()
        let jpeg = wire.withLock { $0.jpeg }
        #expect(throws:RetainedReply.MemoryPressure.self) { try RetainedReply.allowTransfer(123,free:0) }
        #expect(throws:RetainedReply.MemoryPressure.self) { try RetainedReply.validateEdit(jpeg,suffix:"jpg",free:1) }
        try RetainedReply.validateEdit(jpeg,suffix:"jpg")
        var header = jpeg
        let marker = try #require(jpeg.range(of:Data([0xff,0xc0])))
        let start = marker.upperBound + 3
        header.replaceSubrange(start..<(start+4),with:[0x28,0,0x28,0])
        let oversized = header
        #expect(throws:CameraSelection.Failure.self) { try RetainedReply.validateEdit(oversized,suffix:"jpg") }
        let folder = root.appendingPathComponent("big")
        let (history,_,fresh) = try open(folder)
        wire.withLock { state in
            state.jpeg = oversized
            state.frames[0]["result_sha256"] = SHA256.hash(data:oversized).map { String(format:"%02x",$0) }.joined()
        }
        let batch = try #require(UUID(uuidString:wire.withLock { $0.batch }))
        let source = FolderSource(directory:root.appendingPathComponent("card"))
        defer { source.disconnect() }
        let files = try await source.connect().files
        let hits = try await fresh.reconnect(files,on:source)
        try await fresh.restore(batch,files:files,matches:hits,on:source)
        let locked = try await lock(fresh,fresh.snapshot(batch))
        await #expect(throws:CameraSelection.Failure.self) {
            try await fresh.export(batch,frame:1,to:library,confirmingMissingReceipt:locked)
        }
        #expect(try await history.retainedWrite(batch,1) == nil)
        #expect(wire.withLock { $0.frames[0]["attempt"] is NSNull })
        #expect(library.calls == 0)
    }

    @Test func boundedResponsesAndExactMediaRoutes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (db,client,review) = try await copied()
        let server = try open().1
        let path = review.frames[0].preview
        let prefix = owner.uuidString.lowercased() + "/" +
            review.frames[0].identity.parent.uuidString.lowercased() + "/"
        for invalid in ["result.jpg", "review-0.jpg", "review-01.jpg", "preview/20.jpg",
                        "preview//1.jpg", "preview/0.jpg?full", "preview/0%2f.jpg", "../review.jpg"] {
            await #expect(throws:PhotoServiceError.self) {
                try await server.custodyImage(prefix + invalid, result:false) {}
            }
        }
        await #expect(throws:PhotoServiceError.self) { try await server.custodyImage(path, result:true) {} }
        let wrong = path.replacingOccurrences(of: owner.uuidString.lowercased(), with: UUID().uuidString.lowercased())
        await #expect(throws:PhotoServiceError.self) { try await server.custodyImage(wrong, result:false) {} }
        #expect(wire.withLock { $0.downloads.isEmpty })
        let original = wire.withLock { $0.jpeg }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width:1100,height:1))
        let tooWide = renderer.jpegData(withCompressionQuality:0.8) { _ in }
        for invalid in [tooWide, Data(original.dropLast()), Data(repeating:1,count:2_097_153)] {
            wire.withLock { $0.jpeg = invalid }
            await #expect(throws:PhotoServiceError.self) { try await client.review(review,frame:3) }
        }
        wire.withLock { $0.jpeg = original }
        for headers in [["Content-Length":"2097153"],["Content-Length":"\(original.count+1)"],
                        ["Content-Type":"image/heic"]] {
            wire.withLock { $0.headers = headers }
            await #expect(throws:(any Error).self) { try await client.review(review,frame:1) }
        }
        wire.withLock { $0.headers = [:] }
        #expect(try await client.review(review,frame:1) == original)
        _ = try await lock(client,review)
        wire.withLock { $0.headers = ["Content-Length":"52428801"] }
        await #expect(throws:PhotoServiceError.self) { try await client.export(review.batch,frame:1,to:library) }
        #expect(try await db.retainedWrite(review.batch,1) == nil)
        #expect(library.calls == 0)
        #expect(wire.withLock { $0.frames[0]["attempt"] is NSNull })
    }

    @Test func staleOwnerLateCallbackAndRestartReplay() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (db,client,review) = try await copied()
        let batch = review.batch
        let live = SupabasePhotoService(userID:owner,token:{ _ in "unused" })
        #expect(throws:CameraSelection.Failure.self) {
            try RetainedCameraClient(history:db,service:live) { true }
        }
        let prior = try open().1
        let wrong = try ImportHistory(root:root,owner:UUID())
        #expect(throws:CameraSelection.Failure.self) {
            try RetainedCameraClient(history:wrong,service:prior) { true }
        }
        wire.withLock { $0.swapped = true }
        await #expect(throws:CameraSelection.Failure.self) { try await client.snapshot(batch) }
        wire.withLock { $0.swapped = false; $0.revision = UUID().uuidString.lowercased() }
        await #expect(throws:PhotoServiceError.self) { try await lock(client,review) }
        _ = try await lock(client,client.snapshot(batch))
        library.afterWrite = { session.active = false }
        await #expect(throws:CameraSelection.Failure.self) { try await client.export(batch,frame:1,to:library) }
        #expect(library.calls == 1)
        #expect(try await db.retainedWrite(batch,1)?.receipt != nil)
        #expect(wire.withLock { $0.frames[0]["write"] as? String == "writing" })
        session.active = true
        #expect(try await open().2.export(batch,frame:1,to:library) == .saved)
        #expect(library.calls == 1)
        wire.withLock { $0.lose = "start" }
        await #expect(throws:(any Error).self) { try await client.export(batch,frame:2,to:library) }
        #expect(try await open().2.export(batch,frame:2,to:library,retryFailure:true) == .checkPhotos)
        #expect(library.calls == 1)
    }

    @Test func lockedRAWLossRepairAndUncertainCallback() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (db,client,review) = try await copied()
        let batch = review.batch
        _ = try await lock(client,review)
        let id = review.frames[0].identity
        let local = try await db.cameraInventory(batch)
        let raw = try #require(local.frames.first { $0.parent == id.parent && $0.slot == id.slot }?.local)
        try Data(repeating:0,count:Int(id.bytes)).write(to:raw,options:.atomic)
        await #expect(throws:CameraSelection.Failure.self) { try await client.export(batch,frame:1,to:library) }
        #expect(library.calls == 0)
        let folder = root.appendingPathComponent("card")
        let pipeline = CameraImport(service:try open().1,destination:nil,history:db)
        let names = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys:nil)
        for name in names where name.pathExtension == "ARW" {
            try FileManager.default.moveItem(at:name,to:folder.appendingPathComponent(UUID().uuidString+".ARW"))
        }
        let recovered = try await pipeline.run(source:FolderSource(directory:folder),copyOnly:true) { _ in }
        #expect(recovered.recovered == 1)
        library.ambiguous = true
        #expect(try await client.export(batch,frame:1,to:library) == .checkPhotos)
        #expect(try await open().2.export(batch,frame:1,to:library,retryFailure:true) == .checkPhotos)
        #expect(try await db.retainedWrite(batch,1)?.receipt == nil)
        #expect(library.calls == 1)
        #expect(try Data(contentsOf:raw).first == 0)
    }

    #if targetEnvironment(simulator)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUFFLY_SYNTHETIC_CUSTODY_PHOTOS"] == "1"))
    func syntheticPhotoKitCallbackOnPrivateSimulator() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (db,client,review) = try await copied()
        _ = try await lock(client,review)
        let batch = review.batch
        if PHPhotoLibrary.authorizationStatus(for:.addOnly) == .denied {
            await #expect(throws:PhotoLibrary.AccessDenied.self) {
                try await client.export(batch,frame:1,to:PhotoLibrary())
            }
            #expect(try await db.retainedWrite(batch,1) == nil)
            return
        }
        try #require(PHPhotoLibrary.authorizationStatus(for:.addOnly) == .authorized)
        #expect(try await client.export(batch,frame:1,to:PhotoLibrary()) == .saved)
        let saved = try #require(try await db.retainedWrite(batch,1)?.receipt)
        #expect(try await open().2.export(batch,frame:1,to:PhotoLibrary()) == .saved)
        #expect(try await db.retainedWrite(batch,1)?.receipt == saved)
        #expect(wire.withLock { $0.downloads.count } == 1)
        let body = try wire.withLock { try JSONSerialization.data(withJSONObject:$0.requests) }
        Attachment.record(body,named:"synthetic-photokit-rpcs.json")
    }
    #endif
}
#endif
