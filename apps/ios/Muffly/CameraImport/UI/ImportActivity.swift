import Foundation

extension SourceActivity {
    var title: String {
        switch self {
        case .authorizing: "Checking camera access"
        case .browsing: "Looking for a camera"
        case .opening: "Opening camera"
        case .cataloging: "Reading camera catalog"
        case .scanning: "Scanning folder"
        }
    }

    var detail: String? {
        switch self {
        case .authorizing, .browsing: nil
        case .opening(let name): name
        case .cataloging(let name, let percent, let items):
            "\(name) · \(items) items" + (percent > 0 ? " · \(percent)%" : "")
        case .scanning(let files, let filename):
            "\(files) supported \(files == 1 ? "file" : "files")" + (filename.map { " · \($0)" } ?? "")
        }
    }
}

extension PhotoSuggestion {
    var rating: String {
        if originalCopy, let verdict = frame.verdict { return "Unchanged · \(verdict.scoreText)/10" }
        return frame.rating
    }
}

extension RankedFrame {
    var rating: String {
        if let verdict { return "Edited · \(verdict.scoreText)/10" }
        if let score = choice.score { return "Earlier import · \(score)/10" }
        return "Shortlisted for editing"
    }
    var label: String {
        if let verdict { return (verdict.decision == .save ? "Auto pick" : "Your pick") + " · " + rating }
        guard let auto = choice.auto else { return rating }
        return (auto ? "Auto pick" : "Your pick") + " · " + rating
    }
}

extension CopyTiming {
    var speed: String? {
        guard bytes > 0, read > 0 else { return nil }
        let mb = Double(bytes) / 1_000_000
        return String(format: "Read %.1f MB in %.2f s · %.1f MB/s", mb, read, mb / read)
    }

    var breakdown: String {
        String(format: "Copy phase %.2f s · Stage %.2f s · Preview tasks %.2f s (overlap) · Extra preview reads %.1f MB",
               elapsed, staging, preview, Double(previewBytes) / 1_000_000)
    }
}

extension ImportProgress {
    var operation: String {
        switch stage {
        case .connecting: "Starting import"
        case .preparing: "Checking import history"
        case .authorizingPhotos: "Checking Photos access"
        case .reading: "Requesting preview"
        case .transferring: "Copying photo"
        case .checking: "Checking saved queue"
        case .uploadingPreview: "Sending previews"
        case .queued: "Waiting for the server"
        case .selecting: "Preparing the shortlist"
        case .uploadingRAW: "Sending selected original"
        case .developing: "Editing and reviewing"
        case .downloading: "Downloading edit"
        case .confirming: "Confirming delivery"
        case .rejected: selected == nil ? "No pick in this burst" : "Edit declined"
        case .offline: "Waiting to reconnect"
        case .failed: "Server processing failed"
        case .saving: "Saving to Photos"
        case .recording: "Updating import history"
        case .finished: "Import complete"
        }
    }

    var item: String? {
        guard let filename else { return detail }
        let name = detail.map { $0 + " · " + filename } ?? filename
        guard fileBytes > 0 else { return name }
        return name + " · " + ByteCountFormatter.string(fromByteCount: fileBytes, countStyle: .file)
    }

    var counts: String {
        "\(total) new · \(knownShots) already imported or queued"
    }
}

extension CameraFolder.Availability {
    var label: String {
        switch self {
        case .unchecked: "Waiting for first check"
        case .available: "Available"
        case .missing: "Folder not found"
        case .denied: "Access denied"
        case .unavailable: "Couldn’t open folder"
        }
    }
}

/// In-memory events across reconnects. Repeated status updates replace the latest scan count.
struct ImportActivity {
    struct Event: Identifiable {
        let id = UUID()
        let date: Date
        let message: String
        let issue: Bool
    }

    private(set) var events: [Event] = []
    private(set) var started = Date()
    private(set) var lastProgress = Date()
    private(set) var ended: Date?
    private(set) var source: SourceActivity?

    mutating func begin(_ message: String) {
        started = Date()
        ended = nil
        source = nil
        record(message)
    }

    mutating func receive(_ value: SourceActivity) {
        guard value != source else { return }
        if let previous = source, previous.title == value.title,
           events.last?.message.hasPrefix(previous.title) == true {
            events.removeLast()
        }
        source = value
        record(value.title + (value.detail.map { " · " + $0 } ?? ""))
    }

    mutating func update(from old: ImportProgress, to new: ImportProgress, preview: Bool, reading: Bool = false) {
        source = nil
        if new.stage == .preparing {
            record("\(new.sourceName) · \(new.rawFiles) RAW files")
        } else if old.stage == .preparing {
            record(new.counts)
        }
        if !old.safeToUnplug && new.safeToUnplug {
            if let speed = new.timing.speed {
                record(speed)
                record(new.timing.breakdown)
            }
            let count = new.recovered == 0 ? "\(new.copied) originals copied" :
                "\(new.copied) new · \(new.recovered) recovered"
            record(count + (new.sourceName == "Saved queue" ? "" : " · Safe to unplug"))
        }
        if !reading && !old.canBackground && new.canBackground { record("You can switch apps") }
        if new.suggestionsAdded > old.suggestionsAdded {
            record("Optional picks added · \(new.suggestionsAdded - old.suggestionsAdded)")
        }
        if new.picked > old.picked && new.stage == .recording {
            let file = new.filename ?? old.filename ?? "Photo"
            record((preview ? "Preview ready" : "Saved to Photos") + " · " + file)
        }
        if new.stage == .finished {
            finish("\(new.reviewed - new.skipped) reviewed · \(new.picked) \(preview ? "picked" : "saved") · \(new.skipped) skipped")
        } else if old.stage != new.stage || old.filename != new.filename || old.detail != new.detail {
            record(new.operation + (new.item.map { " · " + $0 } ?? ""), issue: [.offline, .failed].contains(new.stage))
        }
    }

    mutating func record(_ message: String, issue: Bool = false) {
        lastProgress = Date()
        events.append(Event(date: lastProgress, message: message, issue: issue))
        if events.count > 100 { events.removeFirst() }
    }

    mutating func finish(_ message: String, issue: Bool = false) {
        record(message, issue: issue)
        ended = lastProgress
    }

    func elapsed(at now: Date) -> String {
        let seconds = max(0, Int((ended ?? now).timeIntervalSince(started)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    func delay(at now: Date, checkingSince: Date? = nil) -> Int? {
        guard ended == nil, source != .browsing else { return nil }
        let seconds = Int(now.timeIntervalSince(checkingSince ?? lastProgress))
        return seconds >= 20 ? seconds : nil
    }

    var report: String {
        events.map { event in
            let time = event.date.formatted(date: .omitted, time: .standard)
            return "\(time)  \(event.message)"
        }.joined(separator: "\n")
    }
}
