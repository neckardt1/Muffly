import CryptoKit
import Foundation
import Security

/// Synchronous single-writer snapshot. No shared access group, server or background access.
struct DeviceJournal {
    enum Failure: Error { case inactive, unavailable }
    let owner: UUID
    private let directory: URL
    var file: URL { directory.appendingPathComponent(owner.uuidString) }

    init(owner: UUID, root: URL = .applicationSupportDirectory) {
        self.owner = owner
        directory = root.appendingPathComponent("Journal-v1", isDirectory: true)
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.neckardt.Muffly.local-journal.v1",
         kSecAttrAccount as String: owner.uuidString,
         kSecAttrSynchronizable as String: false]
    }

    private func key(create: Bool) throws -> SymmetricKey {
        var find = query
        find[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(find as CFDictionary, &item)
        if status == errSecSuccess, let bytes = item as? Data, bytes.count == 32 {
            return SymmetricKey(data: bytes)
        }
        guard create, status == errSecItemNotFound else { throw Failure.unavailable }
        let key = SymmetricKey(size: .bits256)
        var insert = query
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        insert[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailable }
        return key
    }

    func read(signedIn: UUID?) throws -> ObservationSample? {
        guard signedIn == owner else { throw Failure.inactive }
        let bytes: Data
        do { bytes = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        let box = try AES.GCM.SealedBox(combined: bytes)
        let clear = try AES.GCM.open(box, using: key(create: false), authenticating: Data(owner.uuidString.utf8))
        return try JSONDecoder().decode(ObservationSample.self, from: clear)
    }

    func write(_ sample: ObservationSample, signedIn: UUID?, create: Bool = false) throws {
        guard signedIn == owner else { throw Failure.inactive }
        if create {
            // Never replace a locked, damaged or already initialized journal with empty data.
            guard try read(signedIn: signedIn) == nil else { throw Failure.unavailable }
        } else {
            guard FileManager.default.fileExists(atPath: file.path) else { throw Failure.unavailable }
        }
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        guard try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        else { throw Failure.unavailable }
        let box = try AES.GCM.seal(JSONEncoder().encode(sample), using: key(create: create),
                                   authenticating: Data(owner.uuidString.utf8))
        guard let bytes = box.combined else { throw Failure.unavailable }
        try bytes.write(to: file, options: [.atomic, .completeFileProtection])
    }

    func delete(signedIn: UUID?) throws {
        guard signedIn == owner else { throw Failure.inactive }
        do { try FileManager.default.removeItem(at: file) }
        catch CocoaError.fileNoSuchFile { }
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.unavailable }
    }
}
