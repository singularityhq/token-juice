import Foundation
import Testing
@testable import TokenJuiceCore

private struct FlakyProvider: QuotaProvider {
    let providerId: ProviderID = .vibe
    let capabilities = Capabilities(windows: [.monthly], multiAccount: false, requiresRunningCLI: false, tokenMode: .none)
    let results: ActorQueue

    actor ActorQueue {
        private var items: [AccountSnapshot]
        init(_ items: [AccountSnapshot]) { self.items = items }
        func next() -> AccountSnapshot {
            if items.count > 1 { return items.removeFirst() }
            return items[0]
        }
    }

    func discoverAccounts(config: AppConfig) async -> [AccountDescriptor] {
        [AccountDescriptor(id: "flaky::1", providerId: .vibe, label: "Flaky")]
    }

    func fetch(account: AccountDescriptor, config: AppConfig, now: Date) async -> AccountSnapshot {
        await results.next()
    }
}

@Suite("TokenJuiceCore Contracts")
struct TokenJuiceCoreTests {
    let mockNow = DateParsing.iso8601("2026-12-19T12:30:00Z")!

    @Test("Linear projection sanity table values within ±1pp")
    func sanityTableProjections() {
        let claude7d = Projection.compute(usedPct: 94, durationSec: 168 * 3600, resetsAt: DateParsing.iso8601("2026-12-21T08:00:00Z"), now: mockNow)
        #expect(abs((claude7d.projectedPct ?? 0) - 127) <= 1.0)
        #expect(claude7d.paceToWallSec != nil)

        let claude5h = Projection.compute(usedPct: 15, durationSec: 5 * 3600, resetsAt: DateParsing.iso8601("2026-12-19T12:40:00Z"), now: mockNow)
        #expect(abs((claude5h.projectedPct ?? 0) - 16) <= 1.0)
        #expect(claude5h.paceToWallSec == nil)

        let codex = Projection.compute(usedPct: 69, durationSec: 168 * 3600, resetsAt: DateParsing.iso8601("2026-12-22T01:19:51Z"), now: mockNow)
        #expect(abs((codex.projectedPct ?? 0) - 108) <= 1.0)
        #expect(codex.paceToWallSec != nil)

        let vibeReset = DateParsing.iso8601("2027-01-01T00:00:00Z")!
        let monthDur = Projection.calendarMonthDuration(endingAt: vibeReset)!
        let vibePlan = Projection.compute(usedPct: 3.01, durationSec: monthDur, resetsAt: vibeReset, now: mockNow)
        let vibeApi = Projection.compute(usedPct: 4.88, durationSec: monthDur, resetsAt: vibeReset, now: mockNow)
        #expect(abs((vibePlan.projectedPct ?? 0) - 5.0) <= 1.0)
        #expect(abs((vibeApi.projectedPct ?? 0) - 8.2) <= 1.0)

        let agWeek = Projection.compute(usedPct: 36.0, durationSec: 168 * 3600, resetsAt: DateParsing.iso8601("2026-12-20T17:07:44Z"), now: mockNow)
        #expect(abs((agWeek.projectedPct ?? 0) - 43) <= 1.0)

        let ag5h = Projection.compute(usedPct: 0.22, durationSec: 5 * 3600, resetsAt: DateParsing.iso8601("2026-12-19T14:11:09Z"), now: mockNow)
        #expect(abs((ag5h.projectedPct ?? 0) - 0.3) <= 0.2)
    }

    @Test("Rollover, undefined duration, tiny elapsed, and NaN never project or crash")
    func projectionEdgeGuards() {
        let pastReset = DateParsing.iso8601("2026-12-19T12:00:00Z")!
        let rolled = Projection.compute(usedPct: 80, durationSec: 5 * 3600, resetsAt: pastReset, now: mockNow)
        #expect(rolled.isRolledOver == true)
        #expect(rolled.projectedPct == nil)

        let futureReset = DateParsing.iso8601("2026-12-20T00:00:00Z")!
        #expect(Projection.compute(usedPct: 20, durationSec: nil, resetsAt: futureReset, now: mockNow).projectedPct == nil)
        #expect(Projection.compute(usedPct: .nan, durationSec: 3600, resetsAt: futureReset, now: mockNow).projectedPct == nil)
        #expect(Projection.compute(usedPct: .infinity, durationSec: 3600, resetsAt: futureReset, now: mockNow).projectedPct == nil)

        // Elapsed < 60s guard
        let justStartedReset = mockNow.addingTimeInterval(5 * 3600 - 10)
        #expect(Projection.compute(usedPct: 1, durationSec: 5 * 3600, resetsAt: justStartedReset, now: mockNow).projectedPct == nil)

        // Safe formatter never traps on non-finite values
        #expect(Projection.formatPercent(.nan) == "—")
        #expect(Projection.formatPercent(.infinity) == "—")
        #expect(Projection.formatPercent(5000) == "999%")
    }

    @Test("Stale threshold is strictly >12h")
    func staleThreshold() {
        #expect(Projection.statusForFreshness(fetchedAt: mockNow.addingTimeInterval(-38 * 60), now: mockNow) == .live)
        #expect(Projection.statusForFreshness(fetchedAt: mockNow.addingTimeInterval(-12 * 3600), now: mockNow) == .live)
        #expect(Projection.statusForFreshness(fetchedAt: mockNow.addingTimeInterval(-16 * 3600), now: mockNow) == .stale)
    }

    @Test("Rolled-over and stale snapshots never report overBeforeReset")
    func snapshotSeverityGuards() {
        let acc = AccountDescriptor(id: "test::1", providerId: .claude, label: "Test")
        let rolledWin = WindowReading(kind: .sevenDay, label: "7d", usedPct: 95, durationSec: 168 * 3600, resetsAt: mockNow.addingTimeInterval(-60), projectedPct: nil, isRolledOver: true)
        let rolledSnap = AccountSnapshot(account: acc, status: .live, windows: [rolledWin], fetchedAt: mockNow)
        #expect(rolledSnap.severity == .ok)
        #expect(rolledSnap.isOverBeforeReset == false)

        let overWin = WindowReading(kind: .sevenDay, label: "7d", usedPct: 95, durationSec: 168 * 3600, resetsAt: mockNow.addingTimeInterval(3600), projectedPct: 127)
        let staleOver = AccountSnapshot(account: acc, status: .stale, windows: [overWin], fetchedAt: mockNow.addingTimeInterval(-16 * 3600))
        #expect(staleOver.isOverBeforeReset == false)
    }

    @Test("Claude cache parses nested utilization shape and without fetchedAtMs never fabricates now")
    func claudeCacheTimestampGuard() {
        let nestedJSON = """
        {"cachedUsageUtilization":{"fetchedAtMs":1797683661446,"utilization":{"five_hour":{"utilization":15,"utilization_precise":14.5,"resets_at":"2026-12-19T12:40:00+00:00"},"seven_day":{"utilization":94,"utilization_precise":93.6,"resets_at":"2026-12-21T08:00:00+00:00"}}}}
        """.data(using: .utf8)!
        let acc = AccountDescriptor(id: "claude::personal", providerId: .claude, label: "Claude personal")
        let nested = ClaudeProvider.parseUsageCache(data: nestedJSON, account: acc, fileModifiedAt: nil, now: mockNow)
        #expect(nested.status == .live)
        #expect(nested.windows.count == 2)
        #expect(nested.primaryWindow?.label == "7d")
        #expect(nested.companionWindow?.label == "5h")

        let json = """
        {"cachedUsageUtilization":{"seven_day":{"utilization":50.0,"resets_at":"2026-12-21T08:00:00Z"}}}
        """.data(using: .utf8)!
        let noTs = ClaudeProvider.parseUsageCache(data: json, account: acc, fileModifiedAt: nil, now: mockNow)
        #expect(noTs.status == .unknown)

        let staleMtime = mockNow.addingTimeInterval(-16 * 3600)
        let withMtime = ClaudeProvider.parseUsageCache(data: json, account: acc, fileModifiedAt: staleMtime, now: mockNow)
        #expect(withMtime.status == .stale)
    }

    @Test("Parses real sanitized provider fixtures")
    func realFixtureParsing() throws {
        let fixtureDir = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil))

        let claudeData = try Data(contentsOf: fixtureDir.appendingPathComponent("claude-usage.json"))
        let claudeAcc = AccountDescriptor(id: "claude::personal", providerId: .claude, label: "Claude personal", badgeTag: "P")
        let claudeSnap = ClaudeProvider.parseUsageResponse(data: claudeData, account: claudeAcc, fetchedAt: DateParsing.iso8601("2026-12-19T11:52:11Z")!, now: mockNow)
        #expect(claudeSnap.status == .live)
        #expect(claudeSnap.windows.count == 2)
        #expect(claudeSnap.isOverBeforeReset == true)

        let codexData = try Data(contentsOf: fixtureDir.appendingPathComponent("codex-appserver-quota.json"))
        let codexRoot = try JSONSerialization.jsonObject(with: codexData) as! [String: Any]
        let exchanges = codexRoot["exchanges"] as! [[String: Any]]
        let rateEx = exchanges.first(where: { ($0["request"] as? [String: Any])?["method"] as? String == "account/rateLimits/read" })!
        let result = (rateEx["response"] as! [String: Any])["result"] as! [String: Any]
        let codexSnap = CodexProvider.parseRateLimitsResult(result, account: AccountDescriptor(id: "codex::default", providerId: .codex, label: "Codex", badgeTag: "C"), fetchedAt: mockNow, now: mockNow)
        #expect(codexSnap.status == .live)
        #expect(codexSnap.primaryWindow?.usedPct == 69)
        #expect(codexSnap.planName == "Plus")
        #expect(codexSnap.isOverBeforeReset == true)
        #expect(CodexProvider.formatPlanType("pro") == "Pro")
        #expect(CodexProvider.formatPlanType("unknown") == nil)

        let agyData = try Data(contentsOf: fixtureDir.appendingPathComponent("agy-local-quota.json"))
        let agySnap = AntigravityProvider.parseQuotaSummary(data: agyData, account: AccountDescriptor(id: "antigravity::local", providerId: .antigravity, label: "Antigravity"), fetchedAt: mockNow, now: mockNow)
        #expect(agySnap.status == .live)
        #expect(agySnap.windows.count == 2)
        #expect(abs((agySnap.primaryWindow?.usedPct ?? 0) - 35.956) < 0.2)

        let vibeData = try Data(contentsOf: fixtureDir.appendingPathComponent("vibe-budget.json"))
        let vibeSnap = VibeProvider.parseBudgetResponse(data: vibeData, account: AccountDescriptor(id: "vibe::default", providerId: .vibe, label: "Vibe"), fetchedAt: DateParsing.iso8601("2026-12-18T20:29:48Z")!, now: mockNow)
        #expect(vibeSnap.status == .stale)
        #expect(vibeSnap.windows.count == 2)
        #expect(vibeSnap.windows.map(\.displayTag) == ["VIBE", "API"])
        #expect(vibeSnap.windows.compactMap(\.formattedBudgetSummary) == ["$9.04 / $300", "$1.46 / $30"])

        #expect(VibeProvider.resolvePlanName(planType: "CHAT", planName: "INDIVIDUAL") == "Pro")
        #expect(VibeProvider.resolvePlanName(planType: "chat", planName: "TEAM") == "Team")
        #expect(VibeProvider.resolvePlanName(planType: "chat", planName: "EDU") == "Student")
        #expect(VibeProvider.resolvePlanName(planType: "mistral_code", planName: "E") == "Code Enterprise")
        #expect(VibeProvider.resolvePlanName(planType: "api", planName: "PAID") == "PAYG API")
    }

    @Test("OpenCode Go parses nested usage.percent and flat percentUsed, omits rolling projection, and respects disabled config")
    func openCodeAndDisabledDiscovery() async {
        let nestedJSON = """
        {"usage":{"rolling":{"status":"ok","percent":0,"resetsAt":"2026-12-19T18:00:00Z"},"weekly":{"status":"ok","percent":6,"resetsAt":"2026-12-21T00:00:00Z"},"monthly":{"status":"ok","percent":7,"resetsAt":"2027-01-03T03:26:30Z"}}}
        """.data(using: .utf8)!
        let acc = AccountDescriptor(id: "opencode-go::default", providerId: .openCodeGo, label: "OpenCode Go")
        let nested = OpenCodeGoProvider.parseUsageResponse(data: nestedJSON, account: acc, fetchedAt: mockNow, now: mockNow)
        #expect(nested.status == .live)
        #expect(nested.windows.count == 3)
        #expect(nested.windows.first(where: { $0.kind == .monthly })?.usedPct == 7)
        #expect(nested.windows.first(where: { $0.kind == .weekly })?.usedPct == 6)
        #expect(nested.windows.first(where: { $0.kind == .rolling })?.projectedPct == nil)

        let json = """
        {"monthly":{"percentUsed":12.5,"resetsAt":"2027-01-01T00:00:00Z"},"rolling":{"percentUsed":0.0,"resetsAt":"2026-12-19T18:00:00Z"}}
        """.data(using: .utf8)!
        let snap = OpenCodeGoProvider.parseUsageResponse(data: json, account: acc, fetchedAt: mockNow, now: mockNow)
        #expect(snap.windows.first(where: { $0.kind == .rolling })?.projectedPct == nil)
        #expect(snap.windows.first(where: { $0.kind == .monthly })?.projectedPct != nil)

        var cfg = AppConfig()
        cfg.upsert(ProviderConfigEntry(providerId: .openCodeGo, label: "OpenCode Go", enabled: false))
        cfg.upsert(ProviderConfigEntry(providerId: .vibe, label: "Vibe", enabled: false))
        #expect(await OpenCodeGoProvider().discoverAccounts(config: cfg).isEmpty)
        #expect(await VibeProvider().discoverAccounts(config: cfg).isEmpty)
    }

    @Test("AppConfig enforces 0600, strict corrupt detection, and no envVar fallback")
    func appConfigSecurityAndStrictLoad() throws {
        var cfg = AppConfig()
        cfg.upsert(ProviderConfigEntry(providerId: .openCodeGo, label: "OpenCode Go", apiKey: "old_key", orgId: "org_1"))
        cfg.upsert(ProviderConfigEntry(providerId: .openCodeGo, label: "OpenCode Go", apiKey: "new_key", orgId: "org_1"))
        #expect(cfg.providers.count == 1)
        #expect(cfg.providers[0].apiKey == "new_key")

        let envEntry = ProviderConfigEntry(providerId: .vibe, label: "Vibe", apiKey: "stale_key", envVar: "MISSING_ENV")
        #expect(AppConfig.resolveSecret(entry: envEntry, env: [:]) == nil)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tj-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.json")
        try cfg.save(to: file)
        let perms = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        try Data("{corrupt".utf8).write(to: file)
        #expect(throws: AppConfigError.self) {
            _ = try AppConfig.loadStrict(from: file)
        }
    }

    @Test("Early and mid-week over-pace is warning; near-limit (>=85%) or imminent wall (<24h & >=50%) is critical")
    func honestSeverityGating() {
        let acc = AccountDescriptor(id: "codex::default", providerId: .codex, label: "Codex")
        // 17% used, 7% elapsed -> 244% projected -> .warning (over pace), NOT .critical
        let earlyBurst = WindowReading(kind: .weekly, label: "weekly", usedPct: 17, durationSec: 168 * 3600, resetsAt: mockNow.addingTimeInterval(6.5 * 86400), projectedPct: 244, paceToWallSec: 2.5 * 86400, elapsedFraction: 0.07)
        #expect(AccountSnapshot(account: acc, status: .live, windows: [earlyBurst], fetchedAt: mockNow).severity == .warning)

        // 36% used, 21% elapsed (5d 13h left) -> 177% projected, ~2.6d to wall -> .warning (over pace), NOT near limit
        let midWeekFast = WindowReading(kind: .weekly, label: "weekly", usedPct: 36, durationSec: 168 * 3600, resetsAt: mockNow.addingTimeInterval(5.5 * 86400), projectedPct: 177, paceToWallSec: 2.6 * 86400, elapsedFraction: 0.21)
        #expect(AccountSnapshot(account: acc, status: .live, windows: [midWeekFast], fetchedAt: mockNow).severity == .warning)

        // 65% used, <24h to wall -> .critical (hits wall)
        let imminentWall = WindowReading(kind: .weekly, label: "weekly", usedPct: 65, durationSec: 168 * 3600, resetsAt: mockNow.addingTimeInterval(3 * 86400), projectedPct: 130, paceToWallSec: 18 * 3600, elapsedFraction: 0.50)
        #expect(AccountSnapshot(account: acc, status: .live, windows: [imminentWall], fetchedAt: mockNow).severity == .critical)

        // 93% used -> .critical (near limit)
        let highUsed = WindowReading(kind: .sevenDay, label: "7d", usedPct: 93, durationSec: 168 * 3600, resetsAt: mockNow.addingTimeInterval(22 * 3600), projectedPct: 103, paceToWallSec: 3 * 3600, elapsedFraction: 0.90)
        #expect(AccountSnapshot(account: acc, status: .live, windows: [highUsed], fetchedAt: mockNow).severity == .critical)
    }

    @Test("Claude stream-json parses usage_report limits and unauthenticated fallback; agy usage --json parses snake_case")
    func claudeStreamJSONAndAgyCLIJSON() {
        let personalLines: [Data] = [
            Data(#"{"type":"system","subtype":"init"}"#.utf8),
            Data(#"{"type":"assistant","usage_report":{"session":{"total_cost_usd":0},"rate_limits":{"limits":[{"kind":"session","percent":6,"resets_at":"2026-12-19T14:30:00+00:00"},{"kind":"weekly_all","percent":98,"resets_at":"2026-12-21T08:00:00+00:00"},{"kind":"weekly_scoped","percent":3,"resets_at":"2026-12-21T08:00:00+00:00"}]}}}"#.utf8),
            Data(#"{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0,"num_turns":0}"#.utf8)
        ]
        let pAcc = AccountDescriptor(id: "claude::personal", providerId: .claude, label: "Claude personal")
        let pSnap = ClaudeProvider.parseStreamJSON(lines: personalLines, account: pAcc, fetchedAt: mockNow, now: mockNow)
        #expect(pSnap.status == .live)
        #expect(pSnap.windows.count == 2)
        #expect(pSnap.primaryWindow?.kind == .sevenDay)
        #expect(pSnap.primaryWindow?.usedPct == 98)
        #expect(pSnap.companionWindow?.kind == .fiveHour)
        #expect(pSnap.companionWindow?.usedPct == 6)
        #expect(pSnap.sourceDescription == "claude -p /usage")

        let workLines: [Data] = [
            Data(#"{"type":"assistant","usage_report":{"rate_limits":{"limits":[{"kind":"weekly_all","percent":87,"resets_at":"2026-12-22T01:00:00+00:00"},{"kind":"weekly_scoped","percent":6,"resets_at":"2026-12-22T01:00:00+00:00"}]}}}"#.utf8),
            Data(#"{"type":"result","subtype":"success","is_error":false}"#.utf8)
        ]
        let workAcc = AccountDescriptor(id: "claude::work", providerId: .claude, label: "Claude work")
        let workSnap = ClaudeProvider.parseStreamJSON(lines: workLines, account: workAcc, fetchedAt: mockNow, now: mockNow)
        #expect(workSnap.status == .live)
        #expect(workSnap.windows.count == 1)
        #expect(workSnap.primaryWindow?.usedPct == 87)

        let unauthLines: [Data] = [
            Data(#"{"type":"result","subtype":"success","is_error":false,"result":"Estimated cost:        $0.0000\nUsage:                 0 input"}"#.utf8)
        ]
        let unauthSnap = ClaudeProvider.parseStreamJSON(lines: unauthLines, account: workAcc, fetchedAt: mockNow, now: mockNow)
        #expect(unauthSnap.status == .expired)

        let max5JSON = Data(#"{"oauthAccount":{"organizationType":"claude_max","organizationRateLimitTier":"default_claude_max_5x"}}"#.utf8)
        let max20JSON = Data(#"{"oauthAccount":{"organizationType":"claude_max","organizationRateLimitTier":"default_claude_max_20x"}}"#.utf8)
        let proJSON = Data(#"{"oauthAccount":{"organizationType":"claude_pro"}}"#.utf8)
        #expect(ClaudeProvider.parseLocalPlanName(from: max5JSON) == "Max 5x")
        #expect(ClaudeProvider.parseLocalPlanName(from: max20JSON) == "Max 20x")
        #expect(ClaudeProvider.parseLocalPlanName(from: proJSON) == "Pro")
        #expect(ClaudeProvider.formatPlanTier("claude_team") == "Team")
        #expect(ClaudeProvider.formatPlanTier("claude_enterprise") == "Enterprise")

        let agyCLI = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.59676,"reset_time":"2026-12-20T17:07:44Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.86906,"reset_time":"2026-12-20T11:33:39Z"}]}]}}}
        """.data(using: .utf8)!
        let agyAcc = AccountDescriptor(id: "antigravity::local", providerId: .antigravity, label: "Antigravity")
        let snap = AntigravityProvider.parseQuotaSummary(data: agyCLI, account: agyAcc, fetchedAt: mockNow, now: mockNow, sourceDescription: "agy usage --json")
        #expect(snap.status == .live)
        #expect(snap.windows.count == 2)
        #expect(abs((snap.primaryWindow?.usedPct ?? 0) - 40.324) < 0.1)
        #expect(snap.sourceDescription == "agy usage --json")
    }

    @Test("QuotaStore retries once on transient unknown and preserves lastGood")
    func quotaStoreRetryAndLastGood() async {
        let acc = AccountDescriptor(id: "flaky::1", providerId: .vibe, label: "Flaky")
        let win = WindowReading(kind: .monthly, label: "mo", usedPct: 42, durationSec: 30 * 86400, resetsAt: mockNow.addingTimeInterval(10 * 86400), projectedPct: 60)
        let q = FlakyProvider.ActorQueue([
            AccountSnapshot(account: acc, status: .unknown, reason: "transient"),
            AccountSnapshot(account: acc, status: .live, windows: [win], fetchedAt: mockNow, lastGoodPct: 42, lastGoodAt: mockNow),
            AccountSnapshot(account: acc, status: .unknown, reason: "offline"),
            AccountSnapshot(account: acc, status: .unknown, reason: "offline")
        ])
        let tmpCfg = FileManager.default.temporaryDirectory.appendingPathComponent("tj-store-\(UUID().uuidString)/config.json")
        let store = QuotaStore(providers: [FlakyProvider(results: q)], configURL: tmpCfg, historyURL: nil)

        let first = await store.refreshAll(now: mockNow)
        #expect(first.first?.status == .live)
        #expect(first.first?.primaryWindow?.usedPct == 42)

        let second = await store.refreshAll(now: mockNow.addingTimeInterval(60))
        #expect(second.first?.status == .unknown)
        #expect(second.first?.lastGoodPct == 42)
    }

    @Test("LaunchAtLogin writes and removes LaunchAgent plist cleanly")
    func launchAtLoginPlistLifecycle() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tj-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let mgr = LaunchAtLogin(label: "dev.singularityhq.TokenJuice.test", launchAgentsDir: dir)
        #expect(mgr.isEnabled() == false)
        #expect(mgr.registeredExecutablePath() == nil)

        let execPath = "/Users/example/Applications/TokenJuice.app/Contents/MacOS/TokenJuice"
        try mgr.setEnabled(true, executablePath: execPath)
        #expect(mgr.isEnabled() == true)
        #expect(mgr.registeredExecutablePath() == execPath)
        #expect(FileManager.default.fileExists(atPath: mgr.plistURL.path))

        try mgr.setEnabled(false, executablePath: execPath)
        #expect(mgr.isEnabled() == false)
        #expect(!FileManager.default.fileExists(atPath: mgr.plistURL.path))
    }

    @Test("Claude and Codex support arbitrary custom config directories and deduplicate auto-discovered paths")
    func customDirectoryDiscoveryAndDedup() async throws {
        let tmpHome = FileManager.default.temporaryDirectory.appendingPathComponent("tj-home-\(UUID().uuidString)")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: tmpHome) }

        let autoClaude = tmpHome.appendingPathComponent(".claude-work")
        let customClaude = tmpHome.appendingPathComponent("profiles/client-claude")
        let autoCodex = tmpHome.appendingPathComponent(".codex-personal")
        let customCodex = tmpHome.appendingPathComponent("profiles/client-codex")

        for dir in [autoClaude, customClaude, autoCodex, customCodex] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("{}".utf8).write(to: autoClaude.appendingPathComponent(".claude.json"))
        try Data("{}".utf8).write(to: autoCodex.appendingPathComponent("auth.json"))

        var cfg = AppConfig()
        // Duplicate of auto-discovered path + brand new arbitrary path outside ~/.claude-* / ~/.codex-*
        cfg.upsert(ProviderConfigEntry(providerId: .claude, label: "Work Custom", filePath: autoClaude.path))
        cfg.upsert(ProviderConfigEntry(providerId: .claude, label: "Client Claude", filePath: customClaude.path))
        cfg.upsert(ProviderConfigEntry(providerId: .codex, label: "Personal Custom", filePath: autoCodex.path))
        cfg.upsert(ProviderConfigEntry(providerId: .codex, label: "Client Codex", filePath: customCodex.path))

        let claudeAccounts = await ClaudeProvider(homeRoot: tmpHome).discoverAccounts(config: cfg)
        #expect(claudeAccounts.count == 2)
        #expect(claudeAccounts.map(\.label) == ["Work Custom", "Client Claude"])
        #expect(claudeAccounts.allSatisfy { $0.source == .config })

        let codexAccounts = await CodexProvider(homeRoot: tmpHome).discoverAccounts(config: cfg)
        #expect(codexAccounts.count == 2)
        #expect(codexAccounts.map(\.label) == ["Personal Custom", "Client Codex"])
        #expect(codexAccounts.allSatisfy { $0.source == .config })

        // Antigravity returns empty when neither agy binary nor ~/.gemini/antigravity-cli exists
        let agyAccounts = await AntigravityProvider(homeRoot: tmpHome, agyExecutable: "/nonexistent/agy").discoverAccounts(config: cfg)
        #expect(agyAccounts.isEmpty)

        // Upsert replacingId migrates overrides and sortOrder without creating a duplicate
        cfg.sortOrder = ["opencode-go::Old"]
        cfg.accountOverrides["opencode-go::Old"] = AccountOverride(label: "Custom", badgeTag: "O", hidden: false)
        cfg.upsert(ProviderConfigEntry(providerId: .openCodeGo, label: "Old", apiKey: "k1"))
        cfg.upsert(ProviderConfigEntry(providerId: .openCodeGo, label: "Renamed", apiKey: "k1"), replacingId: "opencode-go::Old")
        #expect(cfg.entries(for: .openCodeGo).count == 1)
        #expect(cfg.entries(for: .openCodeGo).first?.label == "Renamed")
        #expect(cfg.sortOrder == ["opencode-go::Renamed"])
        #expect(cfg.accountOverrides["opencode-go::Renamed"]?.badgeTag == "O")
    }

    @Test("HistoryStore appends live quota time-series samples to SQLite with 0600 permissions")
    func historyStoreSQLiteRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tj-hist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("history.sqlite")

        let history = HistoryStore(url: dbURL)
        let codexAcc = AccountDescriptor(id: "codex::default", providerId: .codex, label: "Codex")
        let vibeAcc = AccountDescriptor(id: "vibe::default", providerId: .vibe, label: "Vibe")

        let codexWin = Projection.enrich(kind: .weekly, label: "weekly", usedPct: 36, durationSec: 168 * 3600, resetsAt: mockNow.addingTimeInterval(5 * 86400), now: mockNow)
        let vibeWin = Projection.enrich(kind: .monthly, label: "Vibe · monthly", usedPct: 4.9, durationSec: 31 * 86400, resetsAt: mockNow.addingTimeInterval(12 * 86400), now: mockNow, spentAmount: 14.70, budgetAmount: 300.0, currency: "USD")

        let liveCodex = AccountSnapshot(account: codexAcc, status: .live, windows: [codexWin], fetchedAt: mockNow, planName: "Pro")
        let liveVibe = AccountSnapshot(account: vibeAcc, status: .live, windows: [vibeWin], fetchedAt: mockNow)
        let skippedOffline = AccountSnapshot(account: AccountDescriptor(id: "claude::work", providerId: .claude, label: "Claude work"), status: .unknown, reason: "offline")

        await history.record(snapshots: [liveCodex, liveVibe, skippedOffline], at: mockNow)

        let all = await history.readSamples()
        #expect(all.count == 2)
        #expect(all.first(where: { $0.accountId == "codex::default" })?.planName == "Pro")
        #expect(all.first(where: { $0.accountId == "vibe::default" })?.spentAmount == 14.70)
        #expect(all.first(where: { $0.accountId == "vibe::default" })?.budgetAmount == 300.0)

        let filtered = await history.readSamples(accountId: "codex::default", since: mockNow)
        #expect(filtered.count == 1)

        let perms = (try FileManager.default.attributesOfItem(atPath: dbURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
    }
}
