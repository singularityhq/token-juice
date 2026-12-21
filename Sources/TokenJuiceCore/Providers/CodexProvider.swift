// CONTRACT — CodexProvider
// GUARANTEES:
//   - Spawns `codex app-server --listen stdio://` per CODEX_HOME with zero token reading in our process.
//   - Resolves `codex` across Homebrew/local/PATH so GUI launches work without shell PATH.
//   - Passes minimal env allowlist (never forwards unrelated API keys).
//   - Always passes `refreshToken: false` to `account/read` and `excludeResetCreditDetails: true` to `account/rateLimits/read`.
//   - Waits for `initialize` response before sending `initialized` and rate-limit requests.
//   - Streams stdout with a hard deadline (10s) and terminates process immediately on completion or timeout.
// DOES NOT:
//   - Read, log, copy, or refresh `auth.json`.

import Darwin
import Foundation

public struct CodexProvider: QuotaProvider {
    public let providerId: ProviderID = .codex
    public let capabilities = Capabilities(
        windows: [.weekly, .credits],
        multiAccount: true,
        requiresRunningCLI: false,
        tokenMode: .none
    )

    private let homeRoot: URL
    private let codexExecutable: String?
    private let timeoutSeconds: TimeInterval

    public init(
        homeRoot: URL = FileManager.default.homeDirectoryForCurrentUser,
        codexExecutable: String? = nil,
        timeoutSeconds: TimeInterval = 10
    ) {
        self.homeRoot = homeRoot
        self.codexExecutable = codexExecutable
        self.timeoutSeconds = timeoutSeconds
    }

    public func discoverAccounts(config: AppConfig) async -> [AccountDescriptor] {
        var found: [AccountDescriptor] = []
        var seenPaths = Set<String>()
        let fm = FileManager.default

        // 1. User-configured custom CODEX_HOME accounts (from Settings / config.json)
        for entry in config.entries(for: .codex) where entry.enabled {
            guard let rawPath = entry.filePath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawPath.isEmpty else { continue }
            let expanded = (rawPath as NSString).expandingTildeInPath
            let stdPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
            guard seenPaths.insert(stdPath).inserted else { continue }
            let tag = String(entry.label.prefix(1)).uppercased()
            found.append(AccountDescriptor(
                id: entry.id,
                providerId: .codex,
                label: entry.label,
                badgeTag: tag.isEmpty ? nil : tag,
                homeDir: stdPath,
                credentialRef: stdPath,
                source: .config
            ))
        }

        // 2. Auto-discovered ~/.codex and ~/.codex-* profiles
        if let items = try? fm.contentsOfDirectory(at: homeRoot, includingPropertiesForKeys: [.isDirectoryKey]) {
            let dirs = items
                .filter {
                    let name = $0.lastPathComponent
                    return name == ".codex" || name.hasPrefix(".codex-")
                }
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .filter { fm.fileExists(atPath: $0.appendingPathComponent("auth.json").path) }
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })

            for dir in dirs {
                let stdPath = dir.standardizedFileURL.path
                guard seenPaths.insert(stdPath).inserted else { continue }
                let name = dir.lastPathComponent
                let isDefault = (name == ".codex")
                let suffix = isDefault ? "default" : String(name.dropFirst(".codex-".count))
                guard !suffix.isEmpty else { continue }
                let label = isDefault ? "Codex" : "Codex \(suffix)"
                let tag: String? = isDefault ? nil : String(suffix.prefix(1)).uppercased()
                found.append(AccountDescriptor(
                    id: "codex::\(suffix.lowercased())",
                    providerId: .codex,
                    label: label,
                    badgeTag: tag,
                    homeDir: stdPath,
                    credentialRef: stdPath,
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
        return searchPath("codex", homeRoot: homeRoot)
    }

    private static func searchPath(_ name: String, homeRoot: URL) -> String? {
        let fm = FileManager.default
        var candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            homeRoot.appendingPathComponent(".local/bin/\(name)").path
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/\(name)")
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    public func fetch(account: AccountDescriptor, config: AppConfig, now: Date) async -> AccountSnapshot {
        guard let codexHome = account.homeDir else {
            return AccountSnapshot(account: account, status: .notConfigured, reason: "no CODEX_HOME")
        }
        guard let executablePath = Self.resolveExecutable(explicit: codexExecutable, homeRoot: homeRoot) else {
            return AccountSnapshot(account: account, status: .cliNotRunning, reason: "codex not found")
        }

        let timeout = self.timeoutSeconds
        let homePath = self.homeRoot.path
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let snap = Self.runAppServerFetch(
                    executablePath: executablePath,
                    codexHome: codexHome,
                    homePath: homePath,
                    account: account,
                    now: now,
                    timeoutSeconds: timeout
                )
                continuation.resume(returning: snap)
            }
        }
    }

    private static func runAppServerFetch(
        executablePath: String,
        codexHome: String,
        homePath: String,
        account: AccountDescriptor,
        now: Date,
        timeoutSeconds: TimeInterval
    ) -> AccountSnapshot {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = ["app-server", "--listen", "stdio://"]

        // Minimal allowlist so unrelated API keys never leak into the child process.
        // Always include Homebrew/local bin paths because GUI launches only inherit /usr/bin:/bin.
        var env: [String: String] = ["CODEX_HOME": codexHome, "HOME": homePath]
        for key in ["TMPDIR", "USER", "LANG"] {
            if let v = ProcessInfo.processInfo.environment[key] { env[key] = v }
        }
        let extraPath = "\(homePath)/.local/bin:/opt/homebrew/bin:/usr/local/bin"
        if let existing = ProcessInfo.processInfo.environment["PATH"], !existing.isEmpty {
            env["PATH"] = "\(extraPath):\(existing)"
        } else {
            env["PATH"] = "\(extraPath):/usr/bin:/bin"
        }
        process.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        // Ignore SIGPIPE for safe pipe writes if child exits early.
        let writeFD = stdinPipe.fileHandleForWriting.fileDescriptor
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)

        do {
            try process.run()
        } catch {
            return AccountSnapshot(account: account, status: .cliNotRunning, reason: "codex launch failed")
        }

        defer {
            try? stdinPipe.fileHandleForWriting.close()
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

        func sendLine(_ line: String) -> Bool {
            guard let data = (line + "\n").data(using: .utf8) else { return false }
            do {
                try stdinPipe.fileHandleForWriting.write(contentsOf: data)
                return true
            } catch {
                return false
            }
        }

        let initMsg = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"token-juice","title":"Token Juice","version":"0.2.0"},"capabilities":null}}"#
        guard sendLine(initMsg) else {
            return AccountSnapshot(account: account, status: .cliNotRunning, reason: "codex stdin closed")
        }

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var buffer = Data()
        var didSendPostInit = false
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

            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(readFD, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])

            while let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[..<nlIndex])
                buffer.removeSubrange(...nlIndex)
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let id = obj["id"] as? Int else { continue }

                if id == 1 && !didSendPostInit {
                    didSendPostInit = true
                    _ = sendLine(#"{"jsonrpc":"2.0","method":"initialized"}"#)
                    _ = sendLine(#"{"jsonrpc":"2.0","id":2,"method":"account/read","params":{"refreshToken":false}}"#)
                    _ = sendLine(#"{"jsonrpc":"2.0","id":3,"method":"account/rateLimits/read","params":{"excludeResetCreditDetails":true}}"#)
                } else if id == 3 {
                    if let result = obj["result"] as? [String: Any] {
                        return Self.parseRateLimitsResult(result, account: account, fetchedAt: now, now: now)
                    }
                    return AccountSnapshot(account: account, status: .expired, reason: "login expired")
                }
            }
        }

        return AccountSnapshot(account: account, status: .unknown, reason: Date() >= deadline ? "codex timeout" : "no rateLimits response")
    }

    public static func parseRateLimitsResult(
        _ result: [String: Any],
        account: AccountDescriptor,
        fetchedAt: Date,
        now: Date
    ) -> AccountSnapshot {
        guard let rateLimits = result["rateLimits"] as? [String: Any] else {
            return AccountSnapshot(account: account, status: .unknown, reason: "missing rateLimits")
        }

        var windows: [WindowReading] = []
        for slotKey in ["primary", "secondary"] {
            guard let slot = rateLimits[slotKey] as? [String: Any],
                  let usedPct = slot["usedPercent"] as? Double,
                  usedPct.isFinite else { continue }
            let durationMins = slot["windowDurationMins"] as? Double
            let durationSec = (durationMins?.isFinite == true) ? durationMins.map { $0 * 60 } : nil
            let kind: WindowKind = (durationMins == 300) ? .fiveHour : .weekly
            let label = kind == .fiveHour ? "5h" : "weekly"
            let reset = DateParsing.unixSeconds(slot["resetsAt"] as? Double)
            windows.append(Projection.enrich(
                kind: kind,
                label: label,
                usedPct: usedPct,
                durationSec: durationSec,
                resetsAt: reset,
                now: now
            ))
        }

        guard !windows.isEmpty else {
            return AccountSnapshot(account: account, status: .unknown, reason: "missing primary limit")
        }

        let status = Projection.statusForFreshness(fetchedAt: fetchedAt, now: now)
        let planName = Self.formatPlanType(rateLimits["planType"] as? String)
        return AccountSnapshot(
            account: account,
            status: status,
            windows: windows,
            fetchedAt: fetchedAt,
            lastGoodPct: windows.first?.usedPct,
            lastGoodAt: fetchedAt,
            sourceDescription: "codex app-server",
            planName: planName
        )
    }

    public static func formatPlanType(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty, cleaned != "unknown", cleaned != "none" else { return nil }
        switch cleaned {
        case "free": return "Free"
        case "go": return "Go"
        case "plus": return "Plus"
        case "pro": return "Pro"
        case "prolite", "pro_lite": return "Pro Lite"
        case "team": return "Team"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        case "edu": return "Edu"
        default:
            return cleaned.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
