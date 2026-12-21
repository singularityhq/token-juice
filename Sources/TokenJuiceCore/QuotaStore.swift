// CONTRACT — QuotaStore
// GUARANTEES:
//   - Discovers and fetches providers concurrently so one slow provider never blocks others.
//   - Serializes in-flight fetches per account id.
//   - Retries once on transient `.unknown` before surfacing failure.
//   - Preserves previous `lastGoodPct` / `lastGoodAt` on failure/offline states.
//   - Applies user-defined `accountOverrides` (label, badgeTag, hidden) and `sortOrder`.
//   - Prunes snapshots for accounts no longer returned by discovery.

import Foundation

public actor QuotaStore {
    private let providers: [any QuotaProvider]
    private var snapshotsById: [String: AccountSnapshot] = [:]
    private var inFlightAccountIds: Set<String> = []
    private var config: AppConfig
    private var lastConfigError: String?
    private let configURL: URL
    private let historyStore: HistoryStore?

    public init(
        providers: [any QuotaProvider] = QuotaStore.defaultProviders(),
        configURL: URL = AppConfig.defaultURL,
        historyURL: URL? = HistoryStore.defaultURL
    ) {
        self.providers = providers
        self.configURL = configURL
        self.historyStore = historyURL.map { HistoryStore(url: $0) }
        do {
            self.config = try AppConfig.loadStrict(from: configURL)
            self.lastConfigError = nil
        } catch {
            self.config = AppConfig()
            self.lastConfigError = "corrupt config file"
        }
    }

    public static func defaultProviders() -> [any QuotaProvider] {
        [
            ClaudeProvider(),
            CodexProvider(),
            AntigravityProvider(),
            VibeProvider(),
            OpenCodeGoProvider(),
            CursorProvider()
        ]
    }

    public func currentConfig() -> AppConfig { config }
    public func configLoadError() -> String? { lastConfigError }

    public func saveConfig(_ newConfig: AppConfig) throws {
        if lastConfigError != nil {
            throw AppConfigError.corruptFile("refusing to overwrite corrupt config file")
        }
        try newConfig.save(to: configURL)
        self.config = newConfig
        self.lastConfigError = nil
    }

    public func upsertConfigEntry(_ entry: ProviderConfigEntry, replacingId existingId: String? = nil) throws {
        if lastConfigError != nil {
            throw AppConfigError.corruptFile("refusing to overwrite corrupt config file")
        }
        var next = config
        next.upsert(entry, replacingId: existingId)
        try saveConfig(next)
    }

    public func deleteConfigEntry(id: String) throws {
        if lastConfigError != nil {
            throw AppConfigError.corruptFile("refusing to overwrite corrupt config file")
        }
        var next = config
        next.removeEntry(id: id)
        try saveConfig(next)
    }

    public func setAccountOverride(id: String, override: AccountOverride) throws {
        if lastConfigError != nil {
            throw AppConfigError.corruptFile("refusing to overwrite corrupt config file")
        }
        var next = config
        let isEmpty = (override.label?.isEmpty ?? true) && (override.badgeTag?.isEmpty ?? true) && !override.hidden
        if isEmpty {
            next.accountOverrides.removeValue(forKey: id)
        } else {
            next.accountOverrides[id] = override
        }
        try saveConfig(next)
    }

    public func setSortOrder(_ order: [String]) throws {
        if lastConfigError != nil {
            throw AppConfigError.corruptFile("refusing to overwrite corrupt config file")
        }
        var next = config
        next.sortOrder = order
        try saveConfig(next)
    }

    public func resetSortOrder() throws {
        try setSortOrder([])
    }

    public func setPollInterval(_ seconds: TimeInterval) throws {
        if lastConfigError != nil {
            throw AppConfigError.corruptFile("refusing to overwrite corrupt config file")
        }
        var next = config
        next.pollIntervalSec = max(60, seconds)
        try saveConfig(next)
    }

    public func setMenuBarStyle(_ style: MenuBarStyle) throws {
        if lastConfigError != nil {
            throw AppConfigError.corruptFile("refusing to overwrite corrupt config file")
        }
        var next = config
        next.menuBarStyle = style
        try saveConfig(next)
    }

    public func reloadConfig() {
        do {
            self.config = try AppConfig.loadStrict(from: configURL)
            self.lastConfigError = nil
        } catch {
            self.lastConfigError = "corrupt config file"
        }
    }

    private func applyingOverrides(_ snap: AccountSnapshot) -> AccountSnapshot {
        guard let ov = config.accountOverrides[snap.id] else { return snap }
        let label = (ov.label?.isEmpty == false) ? ov.label! : snap.account.label
        let badge: String? = ov.badgeTag != nil ? (ov.badgeTag!.isEmpty ? nil : ov.badgeTag) : snap.account.badgeTag
        let updatedAccount = AccountDescriptor(
            id: snap.account.id,
            providerId: snap.account.providerId,
            label: label,
            badgeTag: badge,
            homeDir: snap.account.homeDir,
            credentialRef: snap.account.credentialRef,
            source: snap.account.source
        )
        return AccountSnapshot(
            account: updatedAccount,
            status: snap.status,
            windows: snap.windows,
            fetchedAt: snap.fetchedAt,
            lastGoodPct: snap.lastGoodPct,
            lastGoodAt: snap.lastGoodAt,
            reason: snap.reason,
            sourceDescription: snap.sourceDescription,
            planName: snap.planName
        )
    }

    private func sortedRaw(_ values: [AccountSnapshot]) -> [AccountSnapshot] {
        let customOrder = config.sortOrder
        return values.sorted { lhs, rhs in
            let li = customOrder.firstIndex(of: lhs.id)
            let ri = customOrder.firstIndex(of: rhs.id)
            if let li, let ri, li != ri { return li < ri }
            if li != nil && ri == nil { return true }
            if li == nil && ri != nil { return false }

            let lr = Self.sortRank(lhs)
            let rr = Self.sortRank(rhs)
            if lr != rr { return lr < rr }
            let lp = lhs.primaryWindow?.projectedPct ?? lhs.primaryWindow?.usedPct ?? -1
            let rp = rhs.primaryWindow?.projectedPct ?? rhs.primaryWindow?.usedPct ?? -1
            if lp != rp { return lp > rp }
            return lhs.account.label < rhs.account.label
        }
    }

    /// Visible snapshots for the menubar summary panel (overrides applied, hidden filtered out).
    public func orderedSnapshots() -> [AccountSnapshot] {
        sortedRaw(Array(snapshotsById.values))
            .filter { config.accountOverrides[$0.id]?.hidden != true }
            .map(applyingOverrides)
    }

    /// All discovered + configured snapshots for Settings (including hidden ones, overrides applied).
    public func allSnapshotsForSettings() -> [AccountSnapshot] {
        sortedRaw(Array(snapshotsById.values)).map(applyingOverrides)
    }

    public func testCredentials(
        provider: ProviderID,
        label: String,
        apiKey: String?,
        orgId: String?,
        envVar: String?,
        filePath: String? = nil,
        now: Date = Date()
    ) async -> AccountSnapshot {
        let cleanPath = filePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedPath = cleanPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path }
        let entry = ProviderConfigEntry(
            providerId: provider,
            label: label.isEmpty ? provider.displayName : label,
            enabled: true,
            apiKey: (envVar?.isEmpty == false) ? nil : apiKey,
            orgId: provider == .openCodeGo ? orgId : nil,
            filePath: expandedPath,
            envVar: (envVar?.isEmpty == false) ? envVar : nil
        )
        var tempCfg = AppConfig()
        tempCfg.upsert(entry)
        let account = AccountDescriptor(
            id: entry.id,
            providerId: provider,
            label: entry.label,
            homeDir: expandedPath,
            credentialRef: expandedPath,
            source: .config
        )
        switch provider {
        case .claude:
            return await ClaudeProvider().fetch(account: account, config: tempCfg, now: now)
        case .codex:
            return await CodexProvider().fetch(account: account, config: tempCfg, now: now)
        case .vibe:
            return await VibeProvider().fetch(account: account, config: tempCfg, now: now)
        case .openCodeGo:
            return await OpenCodeGoProvider().fetch(account: account, config: tempCfg, now: now)
        default:
            return AccountSnapshot(account: account, status: .unknown, reason: "unsupported test target")
        }
    }

    @discardableResult
    public func refreshAll(now: Date = Date()) async -> [AccountSnapshot] {
        let currentCfg = config
        var discoveredIds = Set<String>()
        var fetchedResults: [AccountSnapshot] = []

        await withTaskGroup(of: (Set<String>, [AccountSnapshot]).self) { group in
            for provider in providers {
                group.addTask {
                    let accounts = await provider.discoverAccounts(config: currentCfg)
                    let ids = Set(accounts.map(\.id))
                    var results: [AccountSnapshot] = []
                    for account in accounts {
                        let snap = await self.fetchWithRetry(provider: provider, account: account, config: currentCfg, now: now)
                        if let snap { results.append(snap) }
                    }
                    return (ids, results)
                }
            }
            for await (ids, batch) in group {
                discoveredIds.formUnion(ids)
                fetchedResults.append(contentsOf: batch)
            }
        }

        snapshotsById = snapshotsById.filter { discoveredIds.contains($0.key) }

        for var result in fetchedResults {
            let prior = snapshotsById[result.id]
            if (result.status == .unknown || result.status == .expired || result.status == .cliNotRunning),
               result.lastGoodPct == nil,
               let priorLast = prior?.lastGoodPct {
                result = AccountSnapshot(
                    account: result.account,
                    status: result.status,
                    windows: [],
                    fetchedAt: result.fetchedAt,
                    lastGoodPct: priorLast,
                    lastGoodAt: prior?.lastGoodAt ?? prior?.fetchedAt,
                    reason: result.reason
                )
            }
            snapshotsById[result.id] = result
        }

        if let historyStore {
            let liveWithLabels = snapshotsById.values
                .filter { $0.status == .live }
                .map(applyingOverrides)
            await historyStore.record(snapshots: liveWithLabels, at: now)
        }

        return orderedSnapshots()
    }

    private func fetchWithRetry(
        provider: any QuotaProvider,
        account: AccountDescriptor,
        config: AppConfig,
        now: Date
    ) async -> AccountSnapshot? {
        guard !inFlightAccountIds.contains(account.id) else { return nil }
        inFlightAccountIds.insert(account.id)
        defer { inFlightAccountIds.remove(account.id) }

        let first = await provider.fetch(account: account, config: config, now: now)
        if first.status == .unknown {
            return await provider.fetch(account: account, config: config, now: now)
        }
        return first
    }

    private static func sortRank(_ snap: AccountSnapshot) -> Int {
        switch snap.status {
        case .live:
            if snap.isOverBeforeReset { return 0 }
            switch snap.severity {
            case .critical: return 1
            case .warning: return 2
            case .watch: return 3
            case .ok: return 4
            }
        case .stale: return 5
        case .loading: return 6
        case .cliNotRunning: return 7
        case .unknown: return 8
        case .expired: return 9
        case .notConfigured: return 10
        }
    }
}
