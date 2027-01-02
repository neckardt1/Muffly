#if DEBUG && MUFFLY_EVIDENCE_CANARY && targetEnvironment(simulator)
    import CryptoKit
    import Foundation
    import Testing
    import UIKit
    import os
    import ImageIO
    @testable import Muffly

    // Intercept only the unconfigured build. The simulator can address one
    // disposable Auth/REST/Storage gateway on this Mac. No account or Keychain.
    private final class LabWire: URLProtocol, SyntheticEvidenceTransport, @unchecked Sendable {
        static let local: URLSession = {
            let c = URLSessionConfiguration.ephemeral
            c.connectionProxyDictionary = [:]
            c.urlCache = nil
            c.httpShouldSetCookies = false
            c.timeoutIntervalForRequest = 12
            return URLSession(configuration: c, delegate: PhotoRedirectBlocker.shared, delegateQueue: nil)
        }()
        static func request(_ path: String) throws -> URLRequest {
            let env = ProcessInfo.processInfo.environment
            guard let number = env["MUFFLY_LOOPBACK_PORT"], let port = Int(number), (49152...65535).contains(port),
                let key = env["MUFFLY_LOOPBACK_KEY"], key.wholeMatch(of: #/sb_publishable_[A-Za-z0-9_-]{31}/#) != nil,
                path.hasPrefix("/"), !path.contains(".."), !path.contains("?"),
                let url = URL(string: "http://127.0.0.1:\(port)\(path)"),
                url.host == "127.0.0.1", url.port == port, url.user == nil
            else { throw URLError(.badURL) }
            var r = URLRequest(url: url)
            r.setValue(key, forHTTPHeaderField: "apikey")
            r.httpMethod = "POST"
            return r
        }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        private var forwarded: URLSessionDataTask?
        static let rawWindow = OSAllocatedUnfairLock(initialState: (start: TimeInterval?.none, end: TimeInterval?.none))
        override func stopLoading() { forwarded?.cancel() }
        override func startLoading() {
            do {
                guard let url = request.url, url.host == "unconfigured.invalid", url.scheme == "https",
                    request.httpMethod == "POST", url.query == nil, url.fragment == nil,
                    url.path.hasPrefix("/rest/v1/rpc/photo_") || url.path.hasPrefix("/storage/v1/object/photos/"),
                    let bearer = request.value(forHTTPHeaderField: "Authorization"), bearer.hasPrefix("Bearer ")
                else { throw URLError(.badURL) }
                let raw = url.path.contains("/raw/")
                if raw { Self.rawWindow.withLock { $0.start = $0.start ?? ProcessInfo.processInfo.systemUptime } }
                var r = try Self.request(url.path)
                for name in ["Content-Type", "X-Muffly-Photo-Result", "Authorization"] {
                    r.setValue(request.value(forHTTPHeaderField: name), forHTTPHeaderField: name)
                }
                if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var bytes = Data()
                    var chunk = [UInt8](repeating: 0, count: 65536)
                    while true {
                        let count = stream.read(&chunk, maxLength: chunk.count)
                        guard count >= 0, bytes.count + count <= 50 * 1024 * 1024 else {
                            throw URLError(.dataLengthExceedsMaximum)
                        }
                        if count == 0 { break }
                        bytes.append(contentsOf: chunk.prefix(count))
                    }
                    r.httpBody = bytes
                } else {
                    r.httpBody = request.httpBody
                }
                forwarded = Self.local.dataTask(with: r) { [weak self] data, response, error in
                    guard let self else { return }
                    guard let result = response as? HTTPURLResponse, let data,
                        let answer = HTTPURLResponse(
                            url: url, statusCode: result.statusCode, httpVersion: nil,
                            headerFields: ["Content-Type": "application/json"])
                    else {
                        client?.urlProtocol(self, didFailWithError: error ?? URLError(.badServerResponse))
                        return
                    }
                    if raw && result.statusCode / 100 == 2 {
                        Self.rawWindow.withLock { $0.end = ProcessInfo.processInfo.systemUptime }
                    }
                    client?.urlProtocol(self, didReceive: answer, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                }
                forwarded?.resume()
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }

    @MainActor @Suite(.serialized)
    struct PhotoEvidenceLoopbackTests {
        private final class Target: CameraSource {
            let bytes: [Data]
            let files: [CameraFile]
            init(_ data: [Data]) {
                bytes = data
                files = data.indices.map { i in
                    CameraFile(
                        id: "usb|lab|DCIM|target\(i).arw|\(data[i].count)|10", name: "target\(i).arw",
                        folder: "DCIM", byteCount: Int64(data[i].count), capturedAt: nil)
                }
            }
            func connect(skippingMetadataFor _: Set<String>) async throws -> CameraCatalog {
                CameraCatalog(name: "Isolated camera", files: files)
            }
            func rawDigest(_ file: CameraFile) async throws -> String {
                SHA256.hash(data: bytes[files.firstIndex(where: { $0.id == file.id })!]).map {
                    String(format: "%02x", $0)
                }.joined()
            }
            func download(_ file: CameraFile, to directory: URL) async throws -> URL {
                let target = directory.appendingPathComponent(file.name)
                try bytes[files.firstIndex(where: { $0.id == file.id })!].write(to: target)
                return target
            }
            func disconnect() {}
        }

        // Only the four pinned public test files. Their IFD0 JPEG offsets
        // and lengths were read independently of ImageIO. No Photos access.
        private func cameraFiles() async throws -> [Data] {
            let inputs = [
                ("a6000", "0cbd81eeb9a45d426bdebf1a3a59208af7bcb212157d25864c5d67d9350120df", 141986, 621129),
                ("7m2", "45417f17a78d85c6459677f6260c58cac5df91b3bf9a9f6608dc079aefdcf769", 143010, 497489),
                ("7rm2", "6347bc46ffb1c05b968c4e7cdc1dad7dd95c7aeddac9c77cae6f4f3ed870c5ee", 48558, 421241),
                ("7m3", "250784580ea527442c09004417bb0eead484f2bf3ee8f9121a776ac65bb50d0f", 151714, 1_150_105),
            ]
            let inspector = BurstInspector()
            let processor = PhotoProcessor()
            var files: [Data] = []
            for (name, expected, offset, length) in inputs {
                let url = URL.documentsDirectory.appendingPathComponent(name + ".ARW")
                let data = try Data(contentsOf: url)
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                try #require(digest == expected)
                let source = try #require(
                    CGImageSourceCreateWithData(data.subdata(in: offset..<offset + length) as CFData, nil))
                let embedded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
                let scope = BurstEvidence.Scope(
                    owner: UUID(), batch: UUID(), parent: UUID(), catalog: UUID(), slot: 0, frame: 1)
                let point = CGPoint(x: 0.25, y: 0.35)
                let preview = try await processor.preview(url)
                let evidence = try await inspector.inspect(
                    url, preview: preview, scope: scope, point: point, detail: .crop)
                let packet = try #require(evidence?.packet(for: scope))
                let bytes = try #require(packet.crop)
                let cropSource = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
                let crop = try #require(CGImageSourceCreateImageAtIndex(cropSource, 0, nil))
                try #require(crop.width == 192 && crop.height == 192)
                try #require(packet.hints.width == embedded.width && packet.hints.height == embedded.height)
                let expectedBox = CGRect(
                    x: floor(point.x * CGFloat(embedded.width)) - 96,
                    y: floor(point.y * CGFloat(embedded.height)) - 96, width: 192, height: 192)
                let reference = try #require(embedded.cropping(to: expectedBox))
                func components(_ pixels: CGImage) -> [Int] {
                    let context = BurstFixtures.canvas(24, 24)
                    context.interpolationQuality = .high
                    context.draw(pixels, in: CGRect(x: 0, y: 0, width: 24, height: 24))
                    let ptr = context.data!.assumingMemoryBound(to: UInt8.self)
                    return (0..<24 * 24 * 4).map { Int(ptr[$0]) }
                }
                let values = components(crop)
                let original = components(reference)
                let error = Double(zip(values, original).reduce(0) { $0 + abs($1.0 - $1.1) }) / Double(values.count)
                print("Camera JPEG", name, embedded.width, embedded.height, "crop mean difference", error)
                #expect(error < 5)
                if name == "7m3" {
                    // CC0 test file. Only the two orientation fields vary. The
                    // embedded JPEG and the sensor data are byte-identical.
                    for tag: UInt8 in [3, 6, 8] {
                        var variant = data
                        try #require(variant[78] == 1 && variant[43038] == 1)
                        variant[78] = tag
                        variant[43038] = tag
                        let testURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".ARW")
                        defer { try? FileManager.default.removeItem(at: testURL) }
                        try variant.write(to: testURL)
                        let target =
                            tag == 3
                            ? CGPoint(x: 0.75, y: 0.65)
                            : tag == 6 ? CGPoint(x: 0.65, y: 0.25) : CGPoint(x: 0.35, y: 0.75)
                        let small = try await processor.preview(testURL)
                        let rotated = try await inspector.inspect(
                            testURL, preview: small, scope: scope, point: target, detail: .crop)
                        let patch = try #require(rotated?.packet(for: scope)?.crop)
                        let src = try #require(CGImageSourceCreateWithData(patch as CFData, nil))
                        let upright = components(try #require(CGImageSourceCreateImageAtIndex(src, 0, nil)))
                        var total = 0
                        for y in 0..<24 {
                            for x in 0..<24 {
                                let pixel =
                                    tag == 3 ? (23 - y) * 24 + 23 - x : tag == 6 ? x * 24 + 23 - y : (23 - x) * 24 + y
                                for c in 0..<4 { total += abs(upright[pixel * 4 + c] - original[(y * 24 + x) * 4 + c]) }
                            }
                        }
                        let delta = Double(total) / Double(original.count)
                        print("CC0 orientation test", tag, delta)
                        #expect(delta < 5)
                    }
                }
                files.append(data)
            }
            return files
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["MUFFLY_LOOPBACK_PORT"] != nil))
        func localRoundTrip() async throws {
            let env = ProcessInfo.processInfo.environment
            try #require(env["MUFFLY_LOOPBACK_PORT"] != nil)
            try #require(PhotoProject.isolated == nil)
            try #require(PhotoProject.url.absoluteString == "https://unconfigured.invalid" && PhotoProject.key.isEmpty)
            var login = try LabWire.request("/auth/v1/signup")
            login.setValue("application/json", forHTTPHeaderField: "Content-Type")
            login.httpBody = try JSONEncoder().encode([
                "email": "lab-\(UUID().uuidString.prefix(16))@example.com",
                "password": UUID().uuidString + UUID().uuidString,
            ])
            let (reply, http) = try await LabWire.local.data(for: login)
            try #require((http as? HTTPURLResponse)?.statusCode == 200)
            struct Session: Decodable {
                struct Owner: Decodable { let id: UUID }
                let access_token: String
                let user: Owner
            }
            let auth = try JSONDecoder().decode(Session.self, from: reply)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LabWire.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let client = SupabasePhotoService(userID: auth.user.id, session: session) { refresh in
                if refresh { throw CancellationError() }
                return auth.access_token
            }
            let model = ImportModel(service: client, root: root)
            LabWire.rawWindow.withLock { $0 = (nil, nil) }
            let set: [Data]
            if env["MUFFLY_LOOPBACK_SONY"] == "1" {
                set = try await cameraFiles()
            } else {
                set = (0..<2).map { BurstFixtures.embedded(BurstFixtures.jpeg(BurstFixtures.render(.focus, 0, $0))) }
            }
            let camera = Target(set)
            defer { model.stop() }
            model.read(.camera, source: camera)
            if env["MUFFLY_LOOPBACK_LEGACY"] == "1" {
                for _ in 0..<900 where client.usage.confirmed.rawBytes == 0 && model.error == nil {
                    try await Task.sleep(for: .milliseconds(40))
                }
                #expect(model.detailAccess?.phase != .allowed)
                #expect(client.usage.confirmed.rawBytes == Int64(set[0].count))
                #expect(model.error == nil)
                print("Ordinary transfer without evidence RPC", client.usage.confirmed.rawBytes)
                return
            }
            for _ in 0..<600 where model.detailAccess?.phase != .allowed && model.error == nil && model.copyError == nil
            {
                try await Task.sleep(for: .milliseconds(30))
            }
            let access = try #require(model.detailAccess)
            try #require(access.phase == .allowed)
            let history = try ImportHistory(root: root, owner: auth.user.id)
            let journal = EvidenceStopJournal(history)
            try #require(try journal.pending() != nil)
            // Withdrawal first retires the local inspector. Require the
            // confirmed server response and the cleared journal below.
            for _ in 0..<1000 {
                if access.confirmedStop || model.error != nil { break }
                try await Task.sleep(for: .milliseconds(60))
            }
            if env["MUFFLY_LOOPBACK_SONY"] == "1" {
                for _ in 0..<500 where client.usage.confirmed.rawBytes < 50_135_040 {
                    try await Task.sleep(for: .milliseconds(50))
                }
                #expect(client.usage.confirmed.rawBytes == 50_135_040)
                let window = LabWire.rawWindow.withLock { $0 }
                let start = try #require(window.start)
                let end = try #require(window.end)
                print(
                    "Loopback RAW seconds", end - start, "Mbit/s",
                    Double(client.usage.confirmed.rawBytes) * 8e-6 / (end - start))
            }
            print(
                "Native final", access.phase, "confirmed stop", access.confirmedStop, "acknowledged bytes",
                client.usage.confirmed.bytes, "raw bytes", client.usage.confirmed.rawBytes, "error", model.error != nil)
            try #require(access.confirmedStop)
            try #require(try journal.pending() == nil)
            try #require(client.usage.confirmed.bytes > 0)
            try #require(model.error == nil)
            model.stop()
            for _ in 0..<150 where model.processing { try await Task.sleep(for: .milliseconds(10)) }
        }
    }
#endif
