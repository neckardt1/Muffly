import Foundation

/// The camera may expose both DSC01234.ARW and DSC01234.JPG for a single shutter press.
struct Shot: Codable, Sendable {
    let original: CameraFile
    let companion: CameraFile?

    var ids: [String] { [original.historyID] + [companion?.id].compactMap { $0 } }
    var date: Date? { original.capturedAt ?? companion?.capturedAt }

    private struct Stem: Hashable {
        let folder: String
        let basename: String
    }

    static func unprocessed(_ files: [CameraFile], excluding processed: Set<String>) -> [Shot] {
        selection(files, excluding: processed).shots
    }

    static func selection(_ files: [CameraFile], excluding processed: Set<String>) -> (shots: [Shot], known: Int) {
        let pairs = Dictionary(grouping: files.filter(\.isSupported)) { file in
            Stem(folder: file.folder, basename: (file.name as NSString).deletingPathExtension.lowercased())
        }

        let paired = pairs.values.flatMap { group -> [Shot] in
            let raws = group.filter(\.isRAW)
            let pictures = group.filter { !$0.isRAW }
            // If several files have the same stem, avoid losing unrelated shots.
            if raws.count == 1, pictures.count == 1 {
                return [Shot(original: raws[0], companion: pictures[0])]
            }
            return raws.map { Shot(original: $0, companion: nil) }
        }

        // A RAW and its JPEG count as one reviewed shot, even if only one ID is known.
        // Filter before sorting so an old card only pays the sorting cost for new shots.
        let shots = paired.filter { processed.isDisjoint(with: $0.ids) }
            .sorted { a, b in
                if a.date == b.date { return a.original.id < b.original.id }
                return (a.date ?? .distantPast) > (b.date ?? .distantPast)
            }
        return (shots, paired.count - shots.count)
    }

    /// A bounded time window keeps a long shoot from collapsing into one pick.
    static func bursts(_ shots: [Shot]) -> [[Shot]] {
        var groups = [[Shot]]()
        var start: Date?
        for shot in shots {
            if let start, let date = shot.date, start.timeIntervalSince(date) <= 3,
               groups[groups.count - 1].count < 20 {
                groups[groups.count - 1].append(shot)
            } else {
                groups.append([shot])
                start = shot.date
            }
        }
        return groups
    }
}
