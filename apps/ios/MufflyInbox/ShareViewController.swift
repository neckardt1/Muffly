import UIKit

// This extension has no session credentials. Only the containing app can upload.
@MainActor
final class ShareViewController: UIViewController {
    private let status = UILabel()
    private let progress = UIProgressView(progressViewStyle: .default)
    private let button = UIButton(type: .system)
    private var copying: Task<Void, Never>?
    private var loading: Progress?
    private var published = false

    override func viewDidLoad() {
        super.viewDidLoad()
        isModalInPresentation = true
        preferredContentSize = CGSize(width: 360, height: 300)
        view.backgroundColor = .systemBackground
        let note = UILabel()
        note.text = "Personal Library stills only. Photos may send one frame of a Burst or omit Live Photo motion. Keep your originals."
        note.textColor = .secondaryLabel
        note.font = .preferredFont(forTextStyle: .body)
        status.font = .preferredFont(forTextStyle: .headline)
        for label in [status, note] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        button.setTitle("Cancel", for: .normal)
        button.addTarget(self, action: #selector(close), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [status, progress, note, button])
        stack.axis = .vertical
        stack.spacing = 16
        let scroll = UIScrollView()
        view.addSubview(scroll)
        scroll.addSubview(stack)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        copying = Task { await receive() }
    }

    @objc private func close() {
        button.isEnabled = false
        if published {
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        } else {
            copying?.cancel()
            loading?.cancel()
            extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        }
    }

    private func receive() async {
        do {
            guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.neckardt.Muffly")
            else { throw InboxDraft.Failure.account }
            guard let items = extensionContext?.inputItems as? [NSExtensionItem],
                  items.allSatisfy({ $0.attachments?.isEmpty == false }) else { throw PhoneStill.Failure.incomplete }
            let providers = items.flatMap { $0.attachments ?? [] }
            let draft = try InboxDraft(group: group, count: providers.count)
            defer { draft.discardUnpublished() }
            let types = try providers.map { try PhoneStill.typeIdentifier(for: $0) }
            var names = [String]()
            for (i, provider) in providers.enumerated() {
                try Task.checkCancellation()
                status.text = "Copying still \(i + 1) of \(providers.count) to Muffly Inbox…"
                let file: URL = try await withCheckedThrowingContinuation { continuation in
                    loading = provider.loadFileRepresentation(forTypeIdentifier: types[i]) { temporary, error in
                        guard let temporary, error == nil else {
                            continuation.resume(throwing: PhoneStill.Failure.incomplete)
                            return
                        }
                        continuation.resume(with: Result {
                            try PhoneStill.copy(temporary, into: draft.directory, index: i)
                        })
                    }
                }
                names.append(file.lastPathComponent)
                progress.progress = Float(names.count) / Float(providers.count)
            }
            try Task.checkCancellation()
            try draft.publish(names)
            published = true
            status.text = "Copied \(names.count) to this iPhone. Open Muffly to start the import."
            button.setTitle("Done", for: .normal)
        } catch {
            let reason = (error as? PhoneStill.Failure)?.errorDescription ??
                (error as? InboxDraft.Failure)?.errorDescription ?? "Check storage and share the stills again."
            status.text = "Nothing submitted. " + reason
            button.setTitle("Close", for: .normal)
        }
        progress.isHidden = true
        loading = nil
    }
}

struct InboxDraft {
    enum Failure: LocalizedError {
        case account, count
        var errorDescription: String? {
            switch self {
            case .account: "Check your signed-in account in Muffly and share again."
            case .count: "Choose 1 to 500 still photos."
            }
        }
    }

    private struct Manifest: Encodable {
        let id, owner: String
        let expected: Int
        let created: Double
        let files: [String]
    }

    private let group: URL
    private let id = UUID().uuidString.lowercased()
    private let owner: String
    private let expected: Int
    let directory: URL

    private static func account(_ group: URL) throws -> String {
        guard let marker = try? String(contentsOf: group.appendingPathComponent("inbox-owner"), encoding: .utf8),
              let user = UUID(uuidString: marker), user.uuidString.lowercased() == marker else { throw Failure.account }
        return marker
    }

    init(group: URL, count: Int) throws {
        guard (1...500).contains(count) else { throw Failure.count }
        self.group = group
        expected = count
        owner = try Self.account(group)
        // If the extension is killed mid-copy, iOS can reclaim the unpublished draft.
        directory = group.appending(path: "Library/Caches/MufflyInbox/" + id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func discardUnpublished() { try? FileManager.default.removeItem(at: directory) }

    func publish(_ names: [String]) throws {
        let fm = FileManager.default
        guard names.count == expected, Set(names).count == expected,
              Set(try fm.contentsOfDirectory(atPath: directory.path)) == Set(names) else {
            throw PhoneStill.Failure.incomplete
        }
        let manifest = Manifest(id: id, owner: owner, expected: expected, created: Date().timeIntervalSince1970, files: names)
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
        var inbox = group.appendingPathComponent("Inbox", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try inbox.setResourceValues(values)
        guard try Self.account(group) == owner else { throw Failure.account }
        // A single same-container rename publishes all files together. No partial
        // directory is ever visible to the importer.
        try fm.moveItem(at: directory, to: inbox.appendingPathComponent(id, isDirectory: true))
    }
}
