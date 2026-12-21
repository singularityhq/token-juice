// CONTRACT — TokenJuiceCore Models
// GUARANTEES:
//   - All domain types are immutable, Sendable value types.
//   - AccountStatus exhaustively represents live, loading, stale, unknown, expired, CLI-off, and unconfigured states.
//   - QuotaProvider exposes read-only discovery and fetch operations only (no refresh/write).
// EXPECTS:
//   - Callers never populate emails into AccountDescriptor.label.
// FAILURE BEHAVIOR:
//   - Invalid or unavailable readings return FetchResult.unknown with optional lastGood snapshot.
// DOES NOT:
//   - Store, log, or refresh credentials.

import Foundation

public enum ProviderID: String, Codable, Sendable, CaseIterable, Identifiable {
    case claude
    case codex
    case antigravity
    case vibe
    case openCodeGo = "opencode-go"
    case cursor

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Gemini / Antigravity"
        case .vibe: return "Mistral Vibe"
        case .openCodeGo: return "OpenCode Go"
        case .cursor: return "Cursor"
        }
    }
}

public enum WindowKind: String, Codable, Sendable, Hashable {
    case fiveHour = "5h"
    case sevenDay = "7d"
    case weekly
    case monthly
    case rolling
    case credits

    public var shortTag: String {
        switch self {
        case .fiveHour: return "5h"
        case .sevenDay: return "7d"
        case .weekly: return "wk"
        case .monthly: return "mo"
        case .rolling: return "roll"
        case .credits: return "cr"
        }
    }

    public var defaultDurationSeconds: TimeInterval? {
        switch self {
        case .fiveHour: return 5 * 3600
        case .sevenDay, .weekly: return 168 * 3600
        case .monthly, .rolling, .credits: return nil
        }
    }
}

public enum TokenMode: String, Codable, Sendable {
    case none
    case fileOnly
    case keychainViaSecurityCLI
    case inMemoryDirectGET
}

public struct Capabilities: Sendable, Equatable {
    public let windows: [WindowKind]
    public let multiAccount: Bool
    public let requiresRunningCLI: Bool
    public let tokenMode: TokenMode

    public init(
        windows: [WindowKind],
        multiAccount: Bool,
        requiresRunningCLI: Bool,
        tokenMode: TokenMode
    ) {
        self.windows = windows
        self.multiAccount = multiAccount
        self.requiresRunningCLI = requiresRunningCLI
        self.tokenMode = tokenMode
    }
}

public enum AccountSource: String, Codable, Sendable {
    case discovered
    case config
}

public struct AccountDescriptor: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let providerId: ProviderID
    public let label: String
    public let badgeTag: String?
    public let homeDir: String?
    public let credentialRef: String?
    public let source: AccountSource

    public init(
        id: String,
        providerId: ProviderID,
        label: String,
        badgeTag: String? = nil,
        homeDir: String? = nil,
        credentialRef: String? = nil,
        source: AccountSource = .discovered
    ) {
        self.id = id
        self.providerId = providerId
        self.label = label
        self.badgeTag = badgeTag
        self.homeDir = homeDir
        self.credentialRef = credentialRef
        self.source = source
    }
}

public enum AccountStatus: String, Codable, Sendable, Equatable {
    case live
    case loading
    case stale
    case unknown
    case expired
    case cliNotRunning
    case notConfigured
}

public enum MenuBarStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case fleetRing = "fleet_ring"
    case colorRing = "color_ring"
    case fuelBars = "fuel_bars"
    case fuelArc = "fuel_arc"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fleetRing: return "Mono Ring"
        case .colorRing: return "Color Ring"
        case .fuelBars: return "Fuel Bars"
        case .fuelArc: return "Fuel Arc"
        }
    }
}

public enum Severity: String, Codable, Sendable, Comparable {
    case ok
    case watch
    case warning
    case critical

    private var rank: Int {
        switch self {
        case .ok: return 0
        case .watch: return 1
        case .warning: return 2
        case .critical: return 3
        }
    }

    public static func < (lhs: Severity, rhs: Severity) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct WindowReading: Codable, Sendable, Equatable, Identifiable {
    public var id: String { label }
    public let kind: WindowKind
    public let label: String
    public let usedPct: Double
    public let remainingPctOriginal: Double?
    public let durationSec: TimeInterval?

    /// Compact uppercase row label for the menu bar popover (e.g. `7D`, `5H`, `WK`, `MO`, `ROLL`, `VIBE`, `API`).
    public var displayTag: String {
        if let dotRange = label.range(of: " · ") {
            let prefix = label[..<dotRange.lowerBound].trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty {
                return prefix.uppercased()
            }
        }
        return kind.shortTag.uppercased()
    }

    public let resetsAt: Date?
    public let projectedPct: Double?
    public let paceToWallSec: TimeInterval?
    public let elapsedFraction: Double?
    public let isRolledOver: Bool
    public let spentAmount: Double?
    public let budgetAmount: Double?
    public let currency: String?

    public var currencySymbol: String {
        switch (currency ?? "USD").uppercased() {
        case "USD": return "$"
        case "EUR": return "€"
        case "GBP": return "£"
        default: return "\((currency ?? "").uppercased()) "
        }
    }

    public static func formatMoney(_ value: Double, symbol: String, compactWhole: Bool = false) -> String {
        guard value.isFinite, value >= 0 else { return "—" }
        if compactWhole, abs(value - value.rounded()) < 0.005 {
            return "\(symbol)\(Int(value.rounded()))"
        }
        if value >= 100 {
            return "\(symbol)\(Int(value.rounded()))"
        }
        return String(format: "%@%.2f", symbol, value)
    }

    /// e.g. `"$9.04 / $300"` for budget-backed windows (Mistral Vibe).
    public var formattedBudgetSummary: String? {
        guard let budget = budgetAmount, budget.isFinite, budget > 0 else { return nil }
        let sym = currencySymbol
        let capStr = Self.formatMoney(budget, symbol: sym, compactWhole: true)
        if let spent = spentAmount, spent.isFinite, spent >= 0 {
            let spentStr = Self.formatMoney(spent, symbol: sym)
            return "\(spentStr) / \(capStr)"
        }
        return capStr
    }

    /// e.g. `"$15"` projected spend at window end based on `projectedPct` and `budgetAmount`.
    public var formattedProjectedSpend: String? {
        guard let budget = budgetAmount, budget.isFinite, budget > 0,
              let proj = projectedPct, proj.isFinite, proj >= 0 else { return nil }
        let est = budget * (proj / 100.0)
        return Self.formatMoney(est, symbol: currencySymbol, compactWhole: est >= 10)
    }

    /// Shared severity rule for both popover bars and account rollups:
    /// - `.critical`: near limit (`usedPct >= 85%`) or imminent wall (`usedPct >= 50%` and `< 24h` to 100%).
    /// - `.warning`: over pace (`projected > 100%`) or `usedPct >= 75%` or `projected >= 90%`.
    public func severity(for status: AccountStatus) -> Severity {
        guard status == .live, !isRolledOver else { return .ok }
        if usedPct >= 85 { return .critical }
        if let p = projectedPct, p > 100 {
            let imminentWall = usedPct >= 50 && (paceToWallSec ?? .infinity) < 24 * 3600
            return imminentWall ? .critical : .warning
        }
        if usedPct >= 75 || (projectedPct ?? 0) >= 90 { return .warning }
        if (projectedPct ?? 0) >= 65 { return .watch }
        return .ok
    }

    public init(
        kind: WindowKind,
        label: String,
        usedPct: Double,
        remainingPctOriginal: Double? = nil,
        durationSec: TimeInterval? = nil,
        resetsAt: Date? = nil,
        projectedPct: Double? = nil,
        paceToWallSec: TimeInterval? = nil,
        elapsedFraction: Double? = nil,
        isRolledOver: Bool = false,
        spentAmount: Double? = nil,
        budgetAmount: Double? = nil,
        currency: String? = nil
    ) {
        self.kind = kind
        self.label = label
        self.usedPct = usedPct
        self.remainingPctOriginal = remainingPctOriginal
        self.durationSec = durationSec
        self.resetsAt = resetsAt
        self.projectedPct = projectedPct
        self.paceToWallSec = paceToWallSec
        self.elapsedFraction = elapsedFraction
        self.isRolledOver = isRolledOver
        self.spentAmount = spentAmount
        self.budgetAmount = budgetAmount
        self.currency = currency
    }
}

public struct AccountSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: String { account.id }
    public let account: AccountDescriptor
    public let status: AccountStatus
    public let windows: [WindowReading]
    public let fetchedAt: Date?
    public let lastGoodPct: Double?
    public let lastGoodAt: Date?
    public let reason: String?
    public let sourceDescription: String?
    public let planName: String?

    public init(
        account: AccountDescriptor,
        status: AccountStatus,
        windows: [WindowReading] = [],
        fetchedAt: Date? = nil,
        lastGoodPct: Double? = nil,
        lastGoodAt: Date? = nil,
        reason: String? = nil,
        sourceDescription: String? = nil,
        planName: String? = nil
    ) {
        self.account = account
        self.status = status
        self.windows = windows
        self.fetchedAt = fetchedAt
        self.lastGoodPct = lastGoodPct
        self.lastGoodAt = lastGoodAt
        self.reason = reason
        self.sourceDescription = sourceDescription
        self.planName = planName
    }

    public var primaryWindow: WindowReading? {
        windows.first(where: { $0.kind == .sevenDay || $0.kind == .weekly || $0.kind == .monthly })
            ?? windows.first
    }

    public var companionWindow: WindowReading? {
        windows.first(where: { $0.kind == .fiveHour && $0.label != primaryWindow?.label })
    }

    /// Honest severity gating delegated to primary window's single-source-of-truth rule.
    public var severity: Severity {
        guard let w = primaryWindow else { return .ok }
        return w.severity(for: status)
    }

    public func ageSeconds(relativeTo now: Date) -> TimeInterval? {
        guard let ts = fetchedAt ?? lastGoodAt else { return nil }
        return max(0, now.timeIntervalSince(ts))
    }

    public var isOverBeforeReset: Bool {
        guard status == .live, let w = primaryWindow, !w.isRolledOver else { return false }
        return (w.projectedPct ?? 0) > 100
    }
}

public protocol QuotaProvider: Sendable {
    var providerId: ProviderID { get }
    var capabilities: Capabilities { get }
    func discoverAccounts(config: AppConfig) async -> [AccountDescriptor]
    func fetch(account: AccountDescriptor, config: AppConfig, now: Date) async -> AccountSnapshot
}
