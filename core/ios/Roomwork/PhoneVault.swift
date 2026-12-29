import Foundation
import CryptoKit
import Security

final class PhoneVault: Vault {
    private struct Secrets: Codable {
        let connection: Connection
        let key: Data
    }

    private struct Journal: Codable {
        let drafts: [String: String]
        let pending: Mutation?
        let stops: [PendingStop]
        let decision: PendingDecision?
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "Roomwork.local.1",
         kSecAttrAccount as String: "paired-phone",
         kSecAttrSynchronizable as String: false]
    }

    private func location() throws -> URL {
        var directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            .appendingPathComponent("Private", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directory.setResourceValues(flags)
        return directory.appendingPathComponent("journal")
    }

    private func credentials() throws -> Secrets? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Failure.storage }
        return try JSONDecoder().decode(Secrets.self, from: data)
    }

    func load() throws -> LocalState? {
        guard let secrets = try credentials() else { return nil }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: location()))
        let plain = try AES.GCM.open(box, using: SymmetricKey(data: secrets.key))
        let journal = try JSONDecoder().decode(Journal.self, from: plain)
        return LocalState(connection: secrets.connection, drafts: journal.drafts,
                          pending: journal.pending, stops: journal.stops, decision: journal.decision)
    }

    func save(_ state: LocalState) throws {
        let previous = try credentials()
        let key: SymmetricKey
        if let previous {
            guard previous.connection.device.deviceId == state.connection.device.deviceId,
                  previous.connection.origin == state.connection.origin else { throw Failure.storage }
            key = SymmetricKey(data: previous.key)
        } else {
            key = SymmetricKey(size: .bits256)
        }
        let journal = Journal(drafts: state.drafts, pending: state.pending, stops: state.stops, decision: state.decision)
        let box = try AES.GCM.seal(JSONEncoder().encode(journal), using: key)
        guard let bytes = box.combined else { throw Failure.storage }
        try bytes.write(to: location(), options: [.atomic, .completeFileProtection])
        if previous == nil {
            let secrets = Secrets(connection: state.connection, key: key.withUnsafeBytes { Data($0) })
            var entry = query
            entry[kSecValueData as String] = try JSONEncoder().encode(secrets)
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else { throw Failure.storage }
        }
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.storage }
        let url = try location()
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
