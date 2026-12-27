import Foundation

/// Only present in builds provisioned for the Share extension. The extension
/// never sees a session token. The main app owns all network requests.
enum PhoneInbox {
    static var group: URL? {
        guard let name = Bundle.main.object(forInfoDictionaryKey: "MufflyInboxGroup") as? String else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: name)
    }

    static func setOwner(_ owner: UUID?) {
        guard let file = group?.appendingPathComponent("inbox-owner") else { return }
        let text = owner?.uuidString.lowercased()
        if let text, (try? String(contentsOf: file, encoding: .utf8)) == text { return }
        try? FileManager.default.removeItem(at: file)
        try? text?.write(to: file, atomically: true, encoding: .utf8)
    }

    static func recover(_ db: ImportHistory, group: URL?) async throws -> Bool {
        let files = FileManager.default
        var added = false
        if let inbox = group?.appendingPathComponent("Inbox"), files.fileExists(atPath: inbox.path) {
            let folders = try files.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
            for folder in folders {
                try Task.checkCancellation()
                guard let batch = try? PhoneBatch.load(folder, owner: db.owner) else { continue }
                let local = db.phoneDirectory(batch.id)
                if try await db.hasInbox(batch.id) {
                    // A crash can leave a second handoff after the SQLite commit.
                    try? files.removeItem(at: folder)
                    continue
                }
                try await db.beginInbox(batch, shared: true)
                if !files.fileExists(atPath: local.path) {
                    do {
                        try files.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try files.moveItem(at: folder, to: local)
                    } catch { continue } // The shared manifest remains available for the next launch.
                }
            }
        }
        for receipt in try await db.inboxReceipts() where !receipt.handedOff {
            try Task.checkCancellation()
            let folder = db.phoneDirectory(receipt.id)
            guard let batch = try? PhoneBatch.load(folder, owner: db.owner) else { continue }
            do {
                try await prepare(batch, in: db)
                added = true
            } catch {
                // Keep this batch incomplete. A damaged still must not stall
                // separate selections or a camera import on every launch.
                try Task.checkCancellation()
            }
        }
        return added
    }

    static func prepare(_ batch: PhoneBatch, in db: ImportHistory) async throws {
        guard batch.complete, batch.owner == db.owner else { throw InboxError.incomplete }
        if try await db.hasInbox(batch.id) { return }
        let directory = db.phoneDirectory(batch.id)
        let processor = PhotoProcessor()
        var images = [CameraFile]()
        for name in batch.files {
            try Task.checkCancellation()
            images.append(try await processor.inboxFile(directory.appendingPathComponent(name), batch: batch.id))
        }
        try Task.checkCancellation()
        try await db.commitInbox(batch, images: images)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("manifest.json"))
    }
}
