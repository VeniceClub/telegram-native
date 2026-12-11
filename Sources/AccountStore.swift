import Foundation
import Security

struct TelegramProfile: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
}

struct APISettings: Codable, Equatable {
    static let resourceName = "TelegramAPI"

    let id: Int32
    let hash: String

    init?(id: String, hash: String) {
        let clean = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let value = Int32(id.trimmingCharacters(in: .whitespacesAndNewlines)), value > 0,
              clean.utf8.count == 32,
              clean.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        self.id = value
        self.hash = clean
    }

    static func bundled(at location: URL?) throws -> APISettings? {
        guard let location else { return nil }
        let payload = try JSONDecoder().decode(Self.self, from: Data(contentsOf: location))
        guard let verified = Self(id: String(payload.id), hash: payload.hash) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return verified
    }
}

enum TelegramAppearance: String, Codable, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "白天模式"
        case .dark: "黑夜模式"
        }
    }
}

struct TelegramPreferences: Codable {
    var profiles: [TelegramProfile] = []
    var selected: UUID?
    var sound = true
    var appearance: TelegramAppearance? = nil
}

struct AccountStore {
    struct LegacyCard: Decodable {
        let id: UUID
        let name: String
        let kind: String?
    }

    struct LegacyState: Decodable {
        let accounts: [LegacyCard]
        let selected: UUID?
    }

    let root: URL
    let legacyFiles: [URL]

    init(root: URL = URL.applicationSupportDirectory.appending(path: "TelegramNative"),
         legacyFiles: [URL]? = nil) {
        self.root = root
        let legacy = URL.applicationSupportDirectory.appending(path: "TelegramDeck")
        self.legacyFiles = legacyFiles ?? ["relay.json", "accounts.json"].map { legacy.appending(path: $0) }
    }

    var info: URL { root.appending(path: "accounts.json") }

    func read() throws -> TelegramPreferences {
        do {
            let data = try Data(contentsOf: info)
            return try JSONDecoder().decode(TelegramPreferences.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            for file in legacyFiles {
                guard let data = try? Data(contentsOf: file),
                      let old = try? JSONDecoder().decode(LegacyState.self, from: data) else { continue }
                let profiles = old.accounts.filter { $0.kind == nil || $0.kind == "telegram" }
                    .map { TelegramProfile(id: $0.id, name: $0.name) }
                let current = profiles.first { $0.id == old.selected } ?? profiles.first
                return TelegramPreferences(profiles: profiles, selected: current?.id)
            }
            return TelegramPreferences()
        }
    }

    func write(_ prefs: TelegramPreferences) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(prefs).write(to: info, options: .atomic)
    }

    func directory(for id: UUID) throws -> URL {
        let directory = root.appending(path: "Accounts/\(id.uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

enum KeychainInteraction: Equatable {
    case quiet, userInitiated
}

protocol TelegramSecrets {
    func loadAPI(_ interaction: KeychainInteraction) throws -> APISettings?
    func saveAPI(_ api: APISettings) throws
    func databaseKey(for id: UUID, interaction: KeychainInteraction, allowCreation: Bool) throws -> Data
}

struct KeychainAccessProblem: LocalizedError {
    let status: OSStatus

    var canRetryInteractively: Bool {
        [errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed, errSecUserCanceled]
            .contains(status)
    }

    var errorDescription: String? {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "错误 \(status)"
        return "无法访问 macOS 钥匙串。\(message)"
    }
}

struct KeychainSecrets: TelegramSecrets {
    let service = "com.telegramdeck.native"

    func loadAPI(_ interaction: KeychainInteraction) throws -> APISettings? {
        try withInteraction(interaction) {
            guard let data = try load("telegram-api") else { return nil }
            return try JSONDecoder().decode(APISettings.self, from: data)
        }
    }

    func saveAPI(_ api: APISettings) throws {
        try save(JSONEncoder().encode(api), as: "telegram-api")
    }

    func databaseKey(for id: UUID, interaction: KeychainInteraction, allowCreation: Bool) throws -> Data {
        try withInteraction(interaction) {
            let name = "database-\(id.uuidString)"
            if let existing = try load(name) { return existing }
            guard allowCreation else { throw KeychainAccessProblem(status: errSecItemNotFound) }
            var data = Data(count: 32)
            let result = data.withUnsafeMutableBytes {
                SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
            }
            guard result == errSecSuccess else { throw KeychainAccessProblem(status: result) }
            try save(data, as: name)
            return data
        }
    }

    private func withInteraction<T>(_ interaction: KeychainInteraction, _ operation: () throws -> T) throws -> T {
        if interaction == .userInitiated { return try operation() }
        var previouslyAllowed = true
        let status = telegram_keychain_begin_quiet(&previouslyAllowed)
        guard status == errSecSuccess else { throw KeychainAccessProblem(status: status) }
        defer { telegram_keychain_end_quiet(previouslyAllowed) }
        return try operation()
    }

    private func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: name]
    }

    private func load(_ name: String) throws -> Data? {
        var attrs = query(name)
        attrs[kSecReturnData as String] = true
        attrs[kSecMatchLimit as String] = kSecMatchLimitOne
        var raw: CFTypeRef?
        let result = SecItemCopyMatching(attrs as CFDictionary, &raw)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = raw as? Data else { throw KeychainAccessProblem(status: result) }
        return data
    }

    private func save(_ data: Data, as name: String) throws {
        var attrs = query(name)
        let updated = SecItemUpdate(attrs as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw KeychainAccessProblem(status: updated) }
        attrs[kSecValueData as String] = data
        let added = SecItemAdd(attrs as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainAccessProblem(status: added) }
    }
}
