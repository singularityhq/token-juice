// CONTRACT — ClaudeProvider
// GUARANTEES:
//   - Zero dependency on personal statusline scripts, logs, or direct Keychain/OAuth reads.
//   - Discovers `.claude` and `.claude-*` config dirs dynamically.
//   - Primary live channel: spawns `claude -p "/usage" --output-format stream-json --verbose
//     --no-session-persistence --safe-mode --strict-mcp-config --tools ""` per account.
//     Zero inference, zero tokens, zero session files written to `~/.claude/projects/`.
//   - Leaves `CLAUDE_CONFIG_DIR` unset for default `~/.claude` (so Claude reads `~/.claude.json`),
//     and sets `CLAUDE_CONFIG_DIR=<dir>` for secondary profiles (e.g. `~/.claude-work`).
//   - Streams stdout via `Darwin.poll()` with a hard deadline (15s) and SIGTERM->SIGKILL cleanup.
//   - Offline fallback: reads `<homeDir>/.claude.json` -> `cachedUsageUtilization` only if CLI fails/times out.
// DOES NOT:
//   - Read Keychain items, refresh OAuth tokens, trigger LLM inference, or write session transcripts.

import Darwin
import Foundation

public struct ClaudeProvider: QuotaProvider {
    public let providerId: ProviderID = .claude
    public let capabilities = Capabilities(
        windows: [.sevenDay, .fiveHour],
        multiAccount: true,
        requiresRunningCLI: false,
        tokenMode: .none
    )

    private let homeRoot: URL
    private let claudeExecutable: String?
    private let timeoutSeconds: TimeInterval

    public init(
        homeRoot: URL = FileManager.default.homeDirectoryForCurrentUser,
        claudeExecutable: String? = nil,
        timeoutSeconds: TimeInterval = 15
    ) {
        self.homeRoot = homeRoot
        self.claudeExecutable = claudeExecutable
        self.timeoutSeconds = timeoutSeconds
    }

    public func discoverAccounts(config: AppConfig) async -> [AccountDescriptor] {
        var found: [AccountDescriptor] = []
        var seenPaths = Set<String>()
        let fm = FileManager.default
        let defaultClaudeDir = homeRoot.appendingPathComponent(".claude").standardizedFileURL.path

        // 1. User-configured custom CLAUDE_CONFIG_DIR accounts (from Settings / config.json)
        for entry in config.entries(for: .claude) where entry.enabled {
            guard let rawPath = entry.filePath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawPath.isEmpty else { continue }
            let expanded = (rawPath as NSString).expandingTildeInPath
            let stdPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
            guard seenPaths.insert(stdPath).inserted else { continue }
            let isDefault = (stdPath == defaultClaudeDir)
            let cacheFile = isDefault
                ? homeRoot.appendingPathComponent(".claude.json").path
                : URL(fileURLWithPath: stdPath).appendingPathComponent(".claude.json").path
            let tag = String(entry.label.prefix(1)).uppercased()
            found.append(AccountDescriptor(
                id: entry.id,
                providerId: .claude,
                label: entry.label,
                badgeTag: tag.isEmpty ? nil : tag,
                homeDir: stdPath,
                credentialRef: cacheFile,
                source: .config
            ))
        }

        // 2. Auto-discovered ~/.claude and ~/.claude-* profiles
        if let items = try? fm.contentsOfDirectory(at: homeRoot, includingPropertiesForKeys: [.isDirectoryKey]) {
            let dirs = items
                .filter {
                    let name = $0.lastPathComponent
                    return name == ".claude" || name.hasPrefix(".claude-")
                }
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })

            for dir in dirs {
                let stdPath = dir.standardizedFileURL.path
                guard seenPaths.insert(stdPath).inserted else { continue }
                let name = dir.lastPathComponent
                let suffix = name == ".claude" ? "personal" : String(name.dropFirst(".claude-".count))
                guard !suffix.isEmpty else { continue }
                let tag = suffix == "personal" ? "P" : String(suffix.prefix(1)).uppercased()
                let label = "Claude \(suffix)"
                let cacheFile = name == ".claude"
                    ? homeRoot.appendingPathComponent(".claude.json").path
                    : dir.appendingPathComponent(".claude.json").path
                guard fm.fileExists(atPath: cacheFile) else { continue }
                found.append(AccountDescriptor(
                    id: "claude::\(suffix)",
                    providerId: .claude,
                    label: label,
                    badgeTag: tag,
                    homeDir: stdPath,
                    credentialRef: cacheFile,
                    source: .discovered
                ))
            }
        }
        return found
    }

    public static func resolveExecutable(explicit: String?, homeRoot: URL) -> String? {
        let fm = FileManager.default
        if let explicit, !explicit.isEmpty {
            if explicit.contains("/") {
                return fm.isExecutableFile(atPath: explicit) ? explicit : nil
            }
            return searchPath(explicit, homeRoot: homeRoot)
        }
        return searchPath("claude", homeRoot: homeRoot)
    }

    private static func searchPath(_ name: String, homeRoot: URL) -> String? {
        let fm = FileManager.default
        var candidates = [
            homeRoot.appendingPathComponent(".local/bin/\(name)").path,
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)"
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/\(name)")
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    public func fetch(account: AccountDescriptor, config: AppConfig, now: Date) async -> AccountSnapshot {
        guard let dirPath = account.homeDir else {
            return AccountSnapshot(account: account, status: .notConfigured, reason: "no Claude config dir", sourceDescription: "claude -p /usage")
        }
        guard let executablePath = Self.resolveExecutable(explicit: claudeExecutable, homeRoot: homeRoot) else {
            if let cached = readCacheFallback(account: account, now: now) {
                return cached
            }
            return AccountSnapshot(account: account, status: .cliNotRunning, reason: "claude CLI not found", sourceDescription: "claude -p /usage")
        }

        let stdDir = URL(fileURLWithPath: (dirPath as NSString).expandingTildeInPath).standardizedFileURL.path
        let defaultClaudeDir = homeRoot.appendingPathComponent(".claude").standardizedFileURL.path
        let isDefaultDir = (stdDir == defaultClaudeDir)
        let configDirEnv: String? = isDefaultDir ? nil : stdDir
        let timeout = self.timeoutSeconds
        let homePath = self.homeRoot.path

        let live = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let snap = Self.runCLIUsage(
                    executablePath: executablePath,
                    configDirEnv: configDirEnv,
                    homePath: homePath,
                    account: account,
                    now: now,
                    timeoutSeconds: timeout
                )
                continuation.resume(returning: snap)
            }
        }

        let planName = Self.readLocalPlanName(fromCachePath: account.credentialRef)

        if live.status == .live || live.status == .expired {
            return Self.attachingPlanName(planName, to: live)
        }

        // Offline/timeout fallback to local cache if present, while preserving real staleness.
        if let cached = readCacheFallback(account: account, now: now) {
            return Self.attachingPlanName(planName, to: cached)
        }
        return Self.attachingPlanName(planName, to: live)
    }

    private static func attachingPlanName(_ planName: String?, to snap: AccountSnapshot) -> AccountSnapshot {
        guard let planName, snap.planName == nil else { return snap }
        return AccountSnapshot(
            account: snap.account,
            status: snap.status,
            windows: snap.windows,
            fetchedAt: snap.fetchedAt,
            lastGoodPct: snap.lastGoodPct,
            lastGoodAt: snap.lastGoodAt,
            reason: snap.reason,
            sourceDescription: snap.sourceDescription,
            planName: planName
        )
    }

    /// Reads non-secret subscription tier metadata from Claude Code's local `.claude.json` (`oauthAccount`).
    public static func readLocalPlanName(fromCachePath path: String?) -> String? {
        guard let path, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return parseLocalPlanName(from: data)
    }

    public static func parseLocalPlanName(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["oauthAccount"] as? [String: Any] else {
            return nil
        }
        let candidates: [String?] = [
            oauth["userRateLimitTier"] as? String,
            oauth["organizationRateLimitTier"] as? String,
            oauth["organizationType"] as? String
        ]
        for raw in candidates {
            if let formatted = formatPlanTier(raw) {
                return formatted
            }
        }
        return nil
    }

    public static func formatPlanTier(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty, lower != "unknown", lower != "none" else { return nil }
        if lower.contains("max_20x") || lower.contains("20x") { return "Max 20x" }
        if lower.contains("max_5x") || lower.contains("5x") { return "Max 5x" }
        if lower.contains("enterprise") { return "Enterprise" }
        if lower.contains("team") { return "Team" }
        if lower.contains("max") { return "Max" }
        if lower.contains("pro") { return "Pro" }
        if lower.contains("free") { return "Free" }
        return nil
    }

    private static func runCLIUsage(
        executablePath: String,
        configDirEnv: String?,
        homePath: String,
        account: AccountDescriptor,
        now: Date,
        timeoutSeconds: TimeInterval
    ) -> AccountSnapshot {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = [
            "-p", "/usage",
            "--output-format", "stream-json",
            "--verbose",
            "--no-session-persistence",
            "--safe-mode",
            "--strict-mcp-config",
            "--tools", ""
        ]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory

        // Minimal allowlist so unrelated API keys never leak into the child process.
        var env: [String: String] = [
            "HOME": homePath,
            "TERM": "dumb"
        ]
        for key in ["USER", "TMPDIR", "LANG"] {
            if let v = ProcessInfo.processInfo.environment[key] { env[key] = v }
        }
        let extraPath = "\(homePath)/.local/bin:/opt/homebrew/bin:/usr/local/bin"
        if let existingPath = ProcessInfo.processInfo.environment["PATH"], !existingPath.isEmpty {
            env["PATH"] = "\(extraPath):\(existingPath)"
        } else {
            env["PATH"] = "\(extraPath):/usr/bin:/bin"
        }
        if let configDirEnv {
            env["CLAUDE_CONFIG_DIR"] = configDirEnv
        }
        process.environment = env

        let stdoutPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return AccountSnapshot(account: account, status: .cliNotRunning, reason: "claude launch failed", sourceDescription: "claude -p /usage")
        }

        defer {
            try? stdoutPipe.fileHandleForReading.close()
            if process.isRunning {
                process.terminate()
                let graceDeadline = Date().addingTimeInterval(0.35)
                while process.isRunning && Date() < graceDeadline {
                    usleep(20_000)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var buffer = Data()
        var lines: [Data] = []
        var sawResult = false
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        while Date() < deadline {
            let remainingMs = max(10, Int(deadline.timeIntervalSinceNow * 1000))
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let pollRes = Darwin.poll(&pfd, 1, Int32(min(remainingMs, 500)))
            if pollRes < 0 { break }
            if pollRes == 0 {
                if !process.isRunning { break }
                continue
            }

            var chunk = [UInt8](repeating: 0, count: 8192)
            let n = Darwin.read(readFD, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])

            while let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[..<nlIndex])
                buffer.removeSubrange(...nlIndex)
                if !lineData.isEmpty {
                    lines.append(lineData)
                    if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                       (obj["type"] as? String) == "result" {
                        sawResult = true
                    }
                }
            }
            if sawResult { break }
        }

        if !buffer.isEmpty {
            lines.append(buffer)
        }

        if lines.isEmpty {
            let reason = Date() >= deadline ? "claude /usage timeout" : "empty claude /usage output"
            return AccountSnapshot(account: account, status: .unknown, reason: reason, sourceDescription: "claude -p /usage")
        }

        return Self.parseStreamJSON(lines: lines, account: account, fetchedAt: now, now: now)
    }

    public static func parseStreamJSON(
        lines: [Data],
        account: AccountDescriptor,
        fetchedAt: Date,
        now: Date
    ) -> AccountSnapshot {
        var sevenDay: WindowReading?
        var fiveHour: WindowReading?
        var sawResult = false
        var resultIsError = false
        var resultText = ""

        for line in lines {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }

            if let report = obj["usage_report"] as? [String: Any],
               let rateLimits = report["rate_limits"] as? [String: Any],
               let limits = rateLimits["limits"] as? [[String: Any]] {
                for item in limits {
                    guard let kind = item["kind"] as? String else { continue }
                    let pct: Double?
                    if let d = item["percent"] as? Double {
                        pct = d
                    } else if let i = item["percent"] as? Int {
                        pct = Double(i)
                    } else {
                        pct = nil
                    }
                    guard let usedPct = pct, usedPct.isFinite, usedPct >= 0 else { continue }
                    let reset = DateParsing.iso8601(item["resets_at"] as? String)

                    switch kind {
                    case "weekly_all":
                        sevenDay = Projection.enrich(
                            kind: .sevenDay,
                            label: "7d",
                            usedPct: usedPct,
                            durationSec: 168 * 3600,
                            resetsAt: reset,
                            now: now
                        )
                    case "session":
                        fiveHour = Projection.enrich(
                            kind: .fiveHour,
                            label: "5h",
                            usedPct: usedPct,
                            durationSec: 5 * 3600,
                            resetsAt: reset,
                            now: now
                        )
                    default:
                        continue
                    }
                }
            }

            if (obj["type"] as? String) == "result" {
                sawResult = true
                resultIsError = (obj["is_error"] as? Bool) ?? false
                if let text = obj["result"] as? String {
                    resultText = text
                }
            }
        }

        let windows = [sevenDay, fiveHour].compactMap { $0 }
        if !windows.isEmpty {
            let status = Projection.statusForFreshness(fetchedAt: fetchedAt, now: now)
            return AccountSnapshot(
                account: account,
                status: status,
                windows: windows,
                fetchedAt: fetchedAt,
                lastGoodPct: windows.first?.usedPct,
                lastGoodAt: fetchedAt,
                sourceDescription: "claude -p /usage"
            )
        }

        if sawResult {
            let lower = resultText.lowercased()
            if resultIsError {
                if lower.contains("log in") || lower.contains("login") || lower.contains("auth") || lower.contains("expired") || lower.contains("unauthorized") {
                    return AccountSnapshot(account: account, status: .expired, reason: "login expired", sourceDescription: "claude -p /usage")
                }
                return AccountSnapshot(account: account, status: .unknown, reason: "claude /usage error", sourceDescription: "claude -p /usage")
            }
            if lower.contains("estimated cost:") {
                return AccountSnapshot(account: account, status: .expired, reason: "not logged in", sourceDescription: "claude -p /usage")
            }
        }

        return AccountSnapshot(account: account, status: .unknown, reason: "no quota windows", sourceDescription: "claude -p /usage")
    }

    private func readCacheFallback(account: AccountDescriptor, now: Date) -> AccountSnapshot? {
        guard let cachePath = account.credentialRef else { return nil }
        let url = URL(fileURLWithPath: cachePath)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let snap = Self.parseUsageCache(data: data, account: account, fileModifiedAt: mtime, now: now)
        return snap.windows.isEmpty ? nil : snap
    }

    public static func parseUsageResponse(
        data: Data,
        account: AccountDescriptor,
        fetchedAt: Date,
        now: Date,
        sourceDescription: String = "Claude OAuth API"
    ) -> AccountSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return AccountSnapshot(account: account, status: .unknown, reason: "invalid JSON", sourceDescription: sourceDescription)
        }
        let body = (root["response"] as? [String: Any]) ?? root

        var windows: [WindowReading] = []
        if let seven = body["seven_day"] as? [String: Any],
           let util = (seven["utilization_precise"] as? Double) ?? (seven["utilization"] as? Double),
           util.isFinite, util >= 0 {
            let reset = DateParsing.iso8601(seven["resets_at"] as? String)
            windows.append(Projection.enrich(
                kind: .sevenDay,
                label: "7d",
                usedPct: util,
                durationSec: 168 * 3600,
                resetsAt: reset,
                now: now
            ))
        }
        if let five = body["five_hour"] as? [String: Any],
           let util = (five["utilization_precise"] as? Double) ?? (five["utilization"] as? Double),
           util.isFinite, util >= 0 {
            let reset = DateParsing.iso8601(five["resets_at"] as? String)
            windows.append(Projection.enrich(
                kind: .fiveHour,
                label: "5h",
                usedPct: util,
                durationSec: 5 * 3600,
                resetsAt: reset,
                now: now
            ))
        }

        guard !windows.isEmpty else {
            return AccountSnapshot(account: account, status: .unknown, reason: "no quota windows", sourceDescription: sourceDescription)
        }

        let status = Projection.statusForFreshness(fetchedAt: fetchedAt, now: now)
        return AccountSnapshot(
            account: account,
            status: status,
            windows: windows,
            fetchedAt: fetchedAt,
            lastGoodPct: windows.first?.usedPct,
            lastGoodAt: fetchedAt,
            sourceDescription: sourceDescription
        )
    }

    public static func parseUsageCache(
        data: Data,
        account: AccountDescriptor,
        fileModifiedAt: Date? = nil,
        now: Date
    ) -> AccountSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cached = root["cachedUsageUtilization"] as? [String: Any] else {
            return AccountSnapshot(account: account, status: .notConfigured, reason: "no cached utilization", sourceDescription: "~/.claude.json")
        }
        let payload = (cached["utilization"] as? [String: Any]) ?? cached
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload) else {
            return AccountSnapshot(account: account, status: .unknown, reason: "invalid cache payload", sourceDescription: "~/.claude.json")
        }
        let fetchedMs = (cached["fetchedAtMs"] as? Double) ?? (cached["fetched_at_ms"] as? Double)
        let fetchedAt: Date?
        if let fetchedMs, fetchedMs.isFinite, fetchedMs > 0 {
            fetchedAt = Date(timeIntervalSince1970: fetchedMs / 1000.0)
        } else {
            fetchedAt = fileModifiedAt
        }
        guard let fetchedAt else {
            return AccountSnapshot(account: account, status: .unknown, reason: "missing cache timestamp", sourceDescription: "~/.claude.json")
        }
        return parseUsageResponse(data: payloadData, account: account, fetchedAt: fetchedAt, now: now, sourceDescription: "~/.claude.json")
    }
}
