// CONTRACT — AppConfig
// GUARANTEES:
//   - Missing config file returns empty default config (zero-config mode).
//   - Corrupt or unreadable config file surfaces an error instead of silently returning empty defaults.
//   - Saves config atomically with parent directory mode 0700 and file created at mode 0600 before writing bytes.
//   - Re-adding an account entry updates the matching provider+label entry without duplicating.
//   - Supports per-account display overrides (custom label, badge tag, hidden) and custom sortOrder.
//   - If `envVar` is specified, `resolveSecret` never silently falls back to plaintext `apiKey`.
// DOES NOT:
//   - Log or print credential values.
//   - Store discovered CLI credentials.

import Darwin
import Foundation

public enum AppConfigError: Error, Sendable, Equatable {
    case corruptFile(String)
    case writeFailed(String)
}

public struct AccountOverride: Codable, Sendable, Equatable {
    public var label: String?
    public var badgeTag: String?
    public var hidden: Bool

    public init(label: String? = nil, badgeTag: String? = nil, hidden: Bool = false) {
        self.label = label
        self.badgeTag = badgeTag
        self.hidden = hidden
    }
}

public struct ProviderConfigEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(providerId.rawValue)::\(label)" }
    public let providerId: ProviderID
    public var label: String
    public var enabled: Bool
    public var pollIntervalSec: TimeInterval?
    public var apiKey: String?
    public var orgId: String?
    public var filePath: String?
    public var envVar: String?

    public init(
        providerId: ProviderID,
        label: String,
        enabled: Bool = true,
        pollIntervalSec: TimeInterval? = nil,
        apiKey: String? = nil,
        orgId: String? = nil,
        filePath: String? = nil,
        envVar: String? = nil
    ) {
        self.providerId = providerId
        self.label = label
        self.enabled = enabled
        self.pollIntervalSec = pollIntervalSec
        self.apiKey = apiKey
        self.orgId = orgId
        self.filePath = filePath
        self.envVar = envVar
    }
}

public struct AppConfig: Codable, Sendable, Equatable {
    public var pollIntervalSec: TimeInterval
    public var providers: [ProviderConfigEntry]
    public var accountOverrides: [String: AccountOverride]
    public var sortOrder: [String]
    public var menuBarStyle: MenuBarStyle

    public init(
        pollIntervalSec: TimeInterval = 300,
        providers: [ProviderConfigEntry] = [],
        accountOverrides: [String: AccountOverride] = [:],
        sortOrder: [String] = [],
        menuBarStyle: MenuBarStyle = .fleetRing
    ) {
        self.pollIntervalSec = pollIntervalSec
        self.providers = providers
        self.accountOverrides = accountOverrides
        self.sortOrder = sortOrder
        self.menuBarStyle = menuBarStyle
    }

    // Backwards-compatible decoding for older config.json files without overrides/sortOrder/menuBarStyle.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pollIntervalSec = try c.decodeIfPresent(TimeInterval.self, forKey: .pollIntervalSec) ?? 300
        self.providers = try c.decodeIfPresent([ProviderConfigEntry].self, forKey: .providers) ?? []
        self.accountOverrides = try c.decodeIfPresent([String: AccountOverride].self, forKey: .accountOverrides) ?? [:]
        self.sortOrder = try c.decodeIfPresent([String].self, forKey: .sortOrder) ?? []
        self.menuBarStyle = try c.decodeIfPresent(MenuBarStyle.self, forKey: .menuBarStyle) ?? .fleetRing
    }

    public func entries(for providerId: ProviderID) -> [ProviderConfigEntry] {
        providers.filter { $0.providerId == providerId }
    }

    public mutating func upsert(_ entry: ProviderConfigEntry, replacingId existingId: String? = nil) {
        if let existingId,
           let idx = providers.firstIndex(where: { $0.id == existingId }) {
            let oldId = providers[idx].id
            providers[idx] = entry
            if oldId != entry.id {
                if let ov = accountOverrides.removeValue(forKey: oldId) {
                    accountOverrides[entry.id] = ov
                }
                sortOrder = sortOrder.map { $0 == oldId ? entry.id : $0 }
            }
            return
        }
        if let idx = providers.firstIndex(where: { $0.providerId == entry.providerId && $0.label == entry.label }) {
            providers[idx] = entry
        } else {
            providers.append(entry)
        }
    }

    public mutating func removeEntry(id: String) {
        providers.removeAll(where: { $0.id == id })
        sortOrder.removeAll(where: { $0 == id })
        accountOverrides.removeValue(forKey: id)
    }

    public static func resolveSecret(entry: ProviderConfigEntry, env: [String: String]) -> String? {
        if let envName = entry.envVar, !envName.isEmpty {
            let v = env[envName]
            return (v?.isEmpty == false) ? v : nil
        }
        if let key = entry.apiKey, !key.isEmpty {
            return key
        }
        return nil
    }

    public static var defaultURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("TokenJuice/config.json")
    }

    public static func loadStrict(from url: URL) throws -> AppConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return AppConfig()
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AppConfigError.corruptFile("unreadable config file")
        }
        do {
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            throw AppConfigError.corruptFile("invalid JSON in config file")
        }
    }

    public func save(to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)

        let tempURL = dir.appendingPathComponent(".config-\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw AppConfigError.writeFailed("could not create temp config file")
        }
        defer { close(fd) }

        let written = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(fd, base.advanced(by: total), raw.count - total)
                if n <= 0 { return -1 }
                total += n
            }
            return total
        }
        guard written == data.count else {
            try? fm.removeItem(at: tempURL)
            throw AppConfigError.writeFailed("incomplete write to temp config file")
        }
        _ = fsync(fd)

        if Darwin.rename(tempURL.path, url.path) != 0 {
            try? fm.removeItem(at: tempURL)
            throw AppConfigError.writeFailed("atomic rename failed")
        }
    }
}
