// CONTRACT — VibeProvider, OpenCodeGoProvider, CursorProvider, EphemeralHTTP
// GUARANTEES:
//   - All HTTP requests use ephemeral URLSessions (no URLCache, no cookies, bounded timeouts).
//   - Config `enabled: false` disables discovery for that provider instead of re-adding a default account.
//   - Handles HTTP 401, 403 (distinguishing WAF vs subscription), and 429 rate limits distinctly.
//   - OpenCode Go `rolling` window never computes a projection (duration undefined in API).

import CryptoKit
import Foundation

public enum EphemeralHTTP {
    public static func makeSession(
        requestTimeout: TimeInterval = 8,
        resourceTimeout: TimeInterval = 12
    ) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = requestTimeout
        cfg.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: cfg)
    }
}

public struct VibeProvider: QuotaProvider {
    public let providerId: ProviderID = .vibe
    public let capabilities = Capabilities(
        windows: [.monthly],
        multiAccount: true,
        requiresRunningCLI: false,
        tokenMode: .inMemoryDirectGET
    )

    private let session: URLSession
    private let env: [String: String]
    private let homeRoot: URL

    public init(
        session: URLSession = EphemeralHTTP.makeSession(),
        env: [String: String] = ProcessInfo.processInfo.environment,
        homeRoot: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.session = session
        self.env = env
        self.homeRoot = homeRoot
    }

    public func discoverAccounts(config: AppConfig) async -> [AccountDescriptor] {
        let allEntries = config.entries(for: .vibe)
        if !allEntries.isEmpty {
            return allEntries.filter(\.enabled).map {
                AccountDescriptor(id: $0.id, providerId: .vibe, label: $0.label, source: .config)
            }
        }
        return [AccountDescriptor(id: "vibe::default", providerId: .vibe, label: "Vibe", source: .discovered)]
    }

    public func fetch(account: AccountDescriptor, config: AppConfig, now: Date) async -> AccountSnapshot {
        let entry = config.entries(for: .vibe).first(where: { $0.id == account.id })
        // Resolution order mirrors Mistral Vibe's own `_api_key.py`: config -> env -> Keychain (`ai.mistral.vibe`).
        let key = entry.flatMap { AppConfig.resolveSecret(entry: $0, env: env) }
            ?? env["MISTRAL_API_KEY"]
            ?? env["VIBE_API_KEY"]
            ?? KeychainCLI.readGenericPassword(service: "ai.mistral.vibe", account: "MISTRAL_API_KEY")
        guard let key, !key.isEmpty else {
            return AccountSnapshot(account: account, status: .notConfigured, reason: "key needed", sourceDescription: "Mistral API")
        }
        guard let url = URL(string: "https://api.mistral.ai/v1/billing/budget") else {
            return AccountSnapshot(account: account, status: .unknown, reason: "bad url")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return AccountSnapshot(account: account, status: .unknown, reason: "network error")
        }
        switch http.statusCode {
        case 200:
            var plan = Self.readCachedPlanName(forKey: key, homeRoot: homeRoot)
            if plan == nil {
                plan = await fetchRemotePlanName(apiKey: key)
            }
            return Self.parseBudgetResponse(data: data, account: account, fetchedAt: now, now: now, planName: plan)
        case 401:
            return AccountSnapshot(account: account, status: .expired, reason: "key expired")
        case 429:
            return AccountSnapshot(account: account, status: .unknown, reason: "rate limited")
        default:
            return AccountSnapshot(account: account, status: .unknown, reason: "HTTP \(http.statusCode)")
        }
    }

    private func fetchRemotePlanName(apiKey: String) async -> String? {
        guard let url = URL(string: "https://console.mistral.ai/api/vibe/whoami") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return Self.resolvePlanName(planType: obj["plan_type"] as? String, planName: obj["plan_name"] as? String)
    }

    public static func readCachedPlanName(forKey apiKey: String, homeRoot: URL) -> String? {
        let cacheURL = homeRoot.appendingPathComponent(".vibe/whoami_cache.json")
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        return parseWhoAmICache(data: data, forKey: apiKey)
    }

    public static func parseWhoAmICache(data: Data, forKey apiKey: String) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let digest = SHA256.hash(data: Data(apiKey.utf8))
        let keyHash32 = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        guard let entry = root[keyHash32] as? [String: Any],
              let payload = entry["payload"] as? [String: Any] else {
            return nil
        }
        return resolvePlanName(planType: payload["plan_type"] as? String, planName: payload["plan_name"] as? String)
    }

    /// Mirrors Mistral Vibe's official `resolve_user_plan(plan_type, plan_name)` mapping.
    public static func resolvePlanName(planType: String?, planName: String?) -> String? {
        guard let kind = planType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !kind.isEmpty else { return nil }
        let name = (planName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        switch kind {
        case "chat":
            switch name {
            case "FREE": return "Free"
            case "INDIVIDUAL": return "Pro"
            case "EDU": return "Student"
            case "TEAM": return "Team"
            default: return nil
            }
        case "mistral_code":
            switch name {
            case "F": return "Free Codestral"
            case "E": return "Code Enterprise"
            default: return nil
            }
        case "api":
            guard !name.isEmpty else { return nil }
            return name.contains("FREE") ? "Free API" : "PAYG API"
        default:
            return nil
        }
    }

    public static func parseBudgetResponse(
        data: Data,
        account: AccountDescriptor,
        fetchedAt: Date,
        now: Date,
        planName: String? = nil
    ) -> AccountSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return AccountSnapshot(account: account, status: .unknown, reason: "invalid JSON")
        }
        let body = (root["response"] as? [String: Any]) ?? root
        var windows: [WindowReading] = []

        func appendBudget(_ key: String, label: String) {
            guard let b = body[key] as? [String: Any] else { return }
            let win = (b["windows"] as? [[String: Any]])?.first
            let pct = (win?["usage_percentage"] as? Double)
                ?? (win?["usage_percentage"] as? Int).map(Double.init)
                ?? (b["usage_percentage"] as? Double)
                ?? (b["usage_percentage"] as? Int).map(Double.init)
            let resetStr = (win?["resets_at"] as? String)
                ?? (b["reset_at"] as? String)
            guard let pct, pct.isFinite, pct >= 0 else { return }
            let spent = (win?["used"] as? Double) ?? (win?["used"] as? Int).map(Double.init)
            let budget = (win?["amount"] as? Double)
                ?? (win?["amount"] as? Int).map(Double.init)
                ?? (b["initial_budget"] as? Double)
                ?? (b["initial_budget"] as? Int).map(Double.init)
            let currency = b["currency"] as? String
            let reset = DateParsing.iso8601(resetStr)
            let duration = reset.flatMap { Projection.calendarMonthDuration(endingAt: $0) }
            windows.append(Projection.enrich(
                kind: .monthly,
                label: label,
                usedPct: pct,
                durationSec: duration,
                resetsAt: reset,
                now: now,
                spentAmount: spent,
                budgetAmount: budget,
                currency: currency
            ))
        }

        appendBudget("vibe_budget", label: "Vibe · monthly")
        appendBudget("api_budget", label: "API · monthly")

        guard !windows.isEmpty else {
            return AccountSnapshot(account: account, status: .unknown, reason: "no budgets")
        }
        return AccountSnapshot(
            account: account,
            status: Projection.statusForFreshness(fetchedAt: fetchedAt, now: now),
            windows: windows,
            fetchedAt: fetchedAt,
            lastGoodPct: windows.first?.usedPct,
            lastGoodAt: fetchedAt,
            sourceDescription: "Mistral API",
            planName: planName
        )
    }
}

public struct OpenCodeGoProvider: QuotaProvider {
    public let providerId: ProviderID = .openCodeGo
    public let capabilities = Capabilities(
        windows: [.monthly, .weekly, .rolling],
        multiAccount: true,
        requiresRunningCLI: false,
        tokenMode: .inMemoryDirectGET
    )

    private let session: URLSession
    private let env: [String: String]

    public init(
        session: URLSession = EphemeralHTTP.makeSession(),
        env: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.session = session
        self.env = env
    }

    public func discoverAccounts(config: AppConfig) async -> [AccountDescriptor] {
        let allEntries = config.entries(for: .openCodeGo)
        if !allEntries.isEmpty {
            return allEntries.filter(\.enabled).map {
                AccountDescriptor(id: $0.id, providerId: .openCodeGo, label: $0.label, source: .config)
            }
        }
        return [AccountDescriptor(id: "opencode-go::default", providerId: .openCodeGo, label: "OpenCode Go", source: .discovered)]
    }

    public func fetch(account: AccountDescriptor, config: AppConfig, now: Date) async -> AccountSnapshot {
        let entry = config.entries(for: .openCodeGo).first(where: { $0.id == account.id })
        let key = (entry.flatMap { AppConfig.resolveSecret(entry: $0, env: env) } ?? env["OPENCODE_GO_API_KEY"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let orgId = (entry?.orgId ?? env["OPENCODE_GO_ORG_ID"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let key, !key.isEmpty else {
            return AccountSnapshot(account: account, status: .notConfigured, reason: "key needed", sourceDescription: "OpenCode Go API")
        }
        guard let url = URL(string: "https://opencode.ai/zen/go/v1/usage") else {
            return AccountSnapshot(account: account, status: .unknown, reason: "bad url", sourceDescription: "OpenCode Go API")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("TokenJuice/0.2.0", forHTTPHeaderField: "User-Agent")
        if let orgId, !orgId.isEmpty {
            req.setValue(orgId, forHTTPHeaderField: "x-opencode-org-id")
        }

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return AccountSnapshot(account: account, status: .unknown, reason: "network error", sourceDescription: "OpenCode Go API")
        }
        switch http.statusCode {
        case 200:
            return Self.parseUsageResponse(data: data, account: account, fetchedAt: now, now: now)
        case 401:
            return AccountSnapshot(account: account, status: .expired, reason: "key expired", sourceDescription: "OpenCode Go API")
        case 403:
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            let isWAF = bodyText.localizedCaseInsensitiveContains("1010") || bodyText.localizedCaseInsensitiveContains("cloudflare")
            return AccountSnapshot(account: account, status: .unknown, reason: isWAF ? "blocked by WAF" : "not subscribed", sourceDescription: "OpenCode Go API")
        case 429:
            return AccountSnapshot(account: account, status: .unknown, reason: "rate limited", sourceDescription: "OpenCode Go API")
        default:
            return AccountSnapshot(account: account, status: .unknown, reason: "HTTP \(http.statusCode)", sourceDescription: "OpenCode Go API")
        }
    }

    public static func parseUsageResponse(
        data: Data,
        account: AccountDescriptor,
        fetchedAt: Date,
        now: Date
    ) -> AccountSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return AccountSnapshot(account: account, status: .unknown, reason: "invalid JSON", sourceDescription: "OpenCode Go API")
        }
        let body = (root["usage"] as? [String: Any]) ?? root
        var windows: [WindowReading] = []
        for (key, kind, dur): (String, WindowKind, TimeInterval?) in [
            ("monthly", .monthly, nil),
            ("weekly", .weekly, 168 * 3600),
            ("rolling", .rolling, nil)
        ] {
            guard let m = body[key] as? [String: Any],
                  let used = Self.extractDouble(from: m, keys: ["percent", "percentUsed", "used_percent", "usage_percentage"]),
                  used.isFinite, used >= 0 else {
                continue
            }
            let reset: Date?
            if let resetStr = (m["resetsAt"] as? String) ?? (m["resets_at"] as? String) {
                reset = DateParsing.iso8601(resetStr)
            } else if let resetNum = Self.extractDouble(from: m, keys: ["resetsAt", "resets_at"]), resetNum.isFinite, resetNum > 0 {
                reset = Date(timeIntervalSince1970: resetNum > 1e12 ? resetNum / 1000.0 : resetNum)
            } else {
                reset = nil
            }
            let effectiveDur = (kind == .monthly) ? reset.flatMap { Projection.calendarMonthDuration(endingAt: $0) } : dur
            windows.append(Projection.enrich(
                kind: kind,
                label: key,
                usedPct: used,
                durationSec: effectiveDur,
                resetsAt: reset,
                now: now
            ))
        }
        guard !windows.isEmpty else {
            return AccountSnapshot(account: account, status: .unknown, reason: "no meters", sourceDescription: "OpenCode Go API")
        }
        return AccountSnapshot(
            account: account,
            status: Projection.statusForFreshness(fetchedAt: fetchedAt, now: now),
            windows: windows,
            fetchedAt: fetchedAt,
            lastGoodPct: windows.first?.usedPct,
            lastGoodAt: fetchedAt,
            sourceDescription: "OpenCode Go API"
        )
    }

    private static func extractDouble(from dict: [String: Any], keys: [String]) -> Double? {
        for k in keys {
            if let d = dict[k] as? Double { return d }
            if let i = dict[k] as? Int { return Double(i) }
            if let n = dict[k] as? NSNumber { return n.doubleValue }
        }
        return nil
    }
}

public struct CursorProvider: QuotaProvider {
    public let providerId: ProviderID = .cursor
    public let capabilities = Capabilities(
        windows: [.monthly],
        multiAccount: false,
        requiresRunningCLI: false,
        tokenMode: .none
    )

    public init() {}

    public func discoverAccounts(config: AppConfig) async -> [AccountDescriptor] {
        // Show Cursor only if explicitly configured; avoids cluttering non-Cursor users.
        let entries = config.entries(for: .cursor).filter(\.enabled)
        return entries.map {
            AccountDescriptor(id: $0.id, providerId: .cursor, label: $0.label, source: .config)
        }
    }

    public func fetch(account: AccountDescriptor, config: AppConfig, now: Date) async -> AccountSnapshot {
        AccountSnapshot(account: account, status: .expired, reason: "expired")
    }
}
