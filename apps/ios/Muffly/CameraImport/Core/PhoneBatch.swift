import Foundation

struct PhotoSavePolicy: Codable, Equatable, Sendable {
    var enabled = true
    var threshold = 90
    var cutoff: Int { enabled ? threshold : 0 }
    static let reviewFirst = Self(enabled: false)
}

enum BatchNote {
    static let limit = 2_000
    static func clean(_ draft: String) -> String? {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

/// One explicit selection. The count is the number of providers, never an
/// assertion about the contents of an album or an Apple Camera Burst.
struct PhoneBatch: Codable, Sendable {
    let id: UUID
    let owner: UUID
    let expected: Int
    let created: Double
    var files: [String]
    var autoSaveTenths: Int?
    var focusNote: String?

    var complete: Bool {
        guard (1...10_000).contains(expected), expected == files.count else { return false }
        return files.enumerated().allSatisfy { index, name in
            let ext = (name as NSString).pathExtension
            return CameraFile.phoneExtensions.contains(ext) && name == String(format: "%04d", index) + "." + ext
        }
    }

    func save(in folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
    }

    static func load(_ folder: URL, owner: UUID) throws -> Self {
        let manifest = try JSONDecoder().decode(Self.self, from: Data(contentsOf: folder.appendingPathComponent("manifest.json")))
        guard manifest.owner == owner, manifest.id.uuidString.lowercased() == folder.lastPathComponent,
              manifest.complete else { throw InboxError.incomplete }
        return manifest
    }

    func jobs(for images: [CameraFile]) throws -> [PhotoJob] {
        guard complete, images.map(\.name) == files,
              images.allSatisfy({ $0.isPhoneStill && $0.id == "inbox/" + id.uuidString + "/" + $0.name })
        else { throw InboxError.incomplete }
        // A picker selection is explicit. Never pair two supplied images as companions.
        let shots = images.map { Shot(original: $0, companion: nil) }.sorted { a, b in
            if a.date == b.date { return a.original.name < b.original.name }
            return (a.date ?? .distantPast) > (b.date ?? .distantPast)
        }
        let bursts = Shot.bursts(shots)
        return bursts.enumerated().map {
            PhotoJob(shots: $0.element, batch: id,
                     part: .init(index: $0.offset, count: bursts.count, autoSaveTenths: autoSaveTenths,
                                 focusNote: focusNote))
        }
    }
}

enum InboxError: LocalizedError {
    case incomplete
    var errorDescription: String? {
        "Couldn’t read every still. Keep your source photos."
    }
}

struct InboxReceipt: Identifiable, Sendable {
    let id: UUID
    let date: Date
    let expected, copied: Int
    let stored: Bool
    let pending, issues, skipped, suggestions, syncing: Int
    let saved, unchanged, verified, unresolvedKeeps: Int
    let notified: Bool

    var handedOff: Bool { copied == expected && expected > 0 }
    var processed: Bool { handedOff && pending == 0 && issues == 0 && skipped == 0 }
    var confirmed: Bool {
        processed && suggestions == 0 && syncing == 0 && unresolvedKeeps == 0 && verified == 0 && saved > 0
    }
}
