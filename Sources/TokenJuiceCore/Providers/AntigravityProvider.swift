// CONTRACT — AntigravityProvider
// GUARANTEES:
//   - Self-managed: tries an already-running local `agy` language server first (fast 18ms),
//     and automatically falls back to spawning `agy usage --json` (zero inference, first-party CLI)
//     so Antigravity quota works even when no interactive `agy` session is open.
//   - Resolves `agy` across Homebrew/local/PATH so GUI launches work without shell PATH.
//   - Uses an ephemeral URLSession and enforces a 12s deadline on `agy usage --json`.
//   - Rejects non-finite `remainingFraction` / `remaining_fraction` and preserves `remainingPctOriginal`.

import Darwin
import Foundation

public struct AntigravityProvider: QuotaProvider {
    public let providerId: ProviderID = .antigravity
    public let capabilities = Capabilities(
        windows: [.weekly, .fiveHour],
        multiAccount: false,
        requiresRunningCLI: false,
        tokenMode: .none
    )

    private let homeRoot: URL
    private let session: URLSession
    private let agyExecutable: String?

    public init(
        homeRoot: URL = FileManager.default.homeDirectoryForCurrentUser,
        session: URLSession = EphemeralHTTP.makeSession(requestTimeout: 3, resourceTimeout: 5),
        agyExecutable: String? = nil
    ) {
        self.homeRoot = homeRoot
        self.session = session
        self.agyExecutable = agyExecutable
    }

    public func discoverAccounts(config: AppConfig) async -> [AccountDescriptor] {
        let stateDir = homeRoot.appendingPathComponent(".gemini/antigravity-cli").path
        let hasCLI = Self.resolveExecutable(explicit: agyExecutable, homeRoot: homeRoot) != nil
        let hasStateDir = FileManager.default.fileExists(atPath: stateDir)
        guard hasCLI || hasStateDir else { return [] }

        return [AccountDescriptor(
            id: "antigravity::local",
            providerId: .antigravity,
            label: "Antigravity",
            badgeTag: nil,
            homeDir: stateDir,
            credentialRef: nil,
            source: .discovered
        )]
    }

    public func fetch(account: AccountDescriptor, config: AppConfig, now: Date) async -> AccountSnapshot {
        // 1. Fast path: attach to already-running local language server if live.
        if let local = await fetchRunningDaemon(account: account, now: now) {
            return local
        }

        // 2. Self-managed path: invoke `agy usage --json` directly (zero tokens spent).
        if let cliSnap = await fetchViaCLI(account: account, now: now) {
            return cliSnap
        }

        return AccountSnapshot(account: account, status: .cliNotRunning, reason: "agy unavailable", sourceDescription: "agy usage --json")
    }

    private func fetchRunningDaemon(account: AccountDescriptor, now: Date) async -> AccountSnapshot? {
        let daemonDir = homeRoot.appendingPathComponent(".gemini/antigravity-cli/daemon")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: daemonDir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return nil
        }

        let sortedFiles = files
            .filter { $0.pathExtension == "json" }
            .sorted {
                let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d0 > d1
            }

        for file in sortedFiles {
            guard let data = try? Data(contentsOf: file),
                  let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let port = (meta["httpPort"] as? Int) ?? (meta["port"] as? Int),
                  port > 0,
                  let csrf = meta["csrfToken"] as? String,
                  !csrf.isEmpty,
                  let url = URL(string: "http://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary") else {
                continue
            }
            if let pid = meta["pid"] as? Int32, pid > 0, kill(pid, 0) != 0 {
                continue
            }

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 3
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            req.setValue(csrf, forHTTPHeaderField: "x-codeium-csrf-token")
            req.httpBody = Data("{}".utf8)

            if let (respData, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200 {
                let snap = Self.parseQuotaSummary(data: respData, account: account, fetchedAt: now, now: now, sourceDescription: "agy local LS")
                if !snap.windows.isEmpty { return snap }
            }
        }
        return nil
    }

    private func fetchViaCLI(account: AccountDescriptor, now: Date) async -> AccountSnapshot? {
        guard let bin = Self.resolveExecutable(explicit: agyExecutable, homeRoot: homeRoot) else { return nil }
        let homePath = self.homeRoot.path
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let snap = Self.runAgyUsageCLI(executablePath: bin, homePath: homePath, account: account, now: now, timeoutSeconds: 12)
                continuation.resume(returning: snap)
            }
        }
    }

    private static func resolveExecutable(explicit: String?, homeRoot: URL) -> String? {
        let fm = FileManager.default
        if let explicit, !explicit.isEmpty {
            if explicit.contains("/") {
                return fm.isExecutableFile(atPath: explicit) ? explicit : nil
            }
            return fm.isExecutableFile(atPath: explicit) ? explicit : nil
        }
        var candidates = [
            homeRoot.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") { candidates.append("\(dir)/agy") }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private static func runAgyUsageCLI(executablePath: String, homePath: String, account: AccountDescriptor, now: Date, timeoutSeconds: TimeInterval) -> AccountSnapshot? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = ["usage", "--json"]
        var env: [String: String] = ["HOME": homePath]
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

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        defer {
            try? stdoutPipe.fileHandleForReading.close()
            if process.isRunning {
                process.terminate()
                let grace = Date().addingTimeInterval(0.3)
                while process.isRunning && Date() < grace { usleep(20_000) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var output = Data()
        var reachedEOF = false
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        while Date() < deadline {
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let res = Darwin.poll(&pfd, 1, 200)
            if res < 0 { break }
            if res == 0 {
                if !process.isRunning { break }
                continue
            }
            var chunk = [UInt8](repeating: 0, count: 8192)
            let n = Darwin.read(readFD, &chunk, chunk.count)
            if n <= 0 {
                reachedEOF = true
                break
            }
            output.append(contentsOf: chunk[0..<n])
        }

        if !reachedEOF && process.isRunning { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0, !output.isEmpty else { return nil }
        let snap = Self.parseQuotaSummary(data: output, account: account, fetchedAt: now, now: now, sourceDescription: "agy usage --json")
        return snap.windows.isEmpty ? nil : snap
    }

    /// Parses BOTH `RetrieveUserQuotaSummary` camelCase (`remainingFraction`, `resetTime`)
    /// AND `agy usage --json` snake_case (`command.data.groups[].buckets[].{remaining_fraction, reset_time}`).
    public static func parseQuotaSummary(
        data: Data,
        account: AccountDescriptor,
        fetchedAt: Date,
        now: Date,
        sourceDescription: String = "agy local LS"
    ) -> AccountSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return AccountSnapshot(account: account, status: .unknown, reason: "invalid JSON", sourceDescription: sourceDescription)
        }
        let inner = ((root["command"] as? [String: Any])?["data"] as? [String: Any])
            ?? ((root["response"] as? [String: Any])?["response"] as? [String: Any])
            ?? (root["response"] as? [String: Any])
            ?? root
        guard let groups = inner["groups"] as? [[String: Any]] else {
            return AccountSnapshot(account: account, status: .unknown, reason: "missing groups", sourceDescription: sourceDescription)
        }

        let targetGroup = groups.first(where: {
            let title = ($0["displayName"] as? String) ?? ($0["name"] as? String) ?? ""
            return title.localizedCaseInsensitiveContains("gemini")
        }) ?? groups.first
        guard let buckets = targetGroup?["buckets"] as? [[String: Any]] else {
            return AccountSnapshot(account: account, status: .unknown, reason: "missing buckets", sourceDescription: sourceDescription)
        }

        var windows: [WindowReading] = []
        for b in buckets {
            guard let remaining = (b["remainingFraction"] as? Double)
                ?? (b["remaining_fraction"] as? Double)
                ?? (b["remainingFraction"] as? Int).map(Double.init)
                ?? (b["remaining_fraction"] as? Int).map(Double.init),
                  remaining.isFinite else { continue }
            let winName = (b["window"] as? String) ?? "weekly"
            let kind: WindowKind = winName == "5h" ? .fiveHour : .weekly
            let usedPct = max(0, min(100, (1.0 - remaining) * 100.0))
            let resetStr = (b["resetTime"] as? String) ?? (b["reset_time"] as? String)
            let reset = DateParsing.iso8601(resetStr)
            windows.append(Projection.enrich(
                kind: kind,
                label: kind == .fiveHour ? "5h" : "weekly",
                usedPct: usedPct,
                remainingPctOriginal: max(0, min(100, remaining * 100.0)),
                durationSec: kind.defaultDurationSeconds,
                resetsAt: reset,
                now: now
            ))
        }

        guard !windows.isEmpty else {
            return AccountSnapshot(account: account, status: .unknown, reason: "no buckets", sourceDescription: sourceDescription)
        }

        return AccountSnapshot(
            account: account,
            status: Projection.statusForFreshness(fetchedAt: fetchedAt, now: now),
            windows: windows,
            fetchedAt: fetchedAt,
            lastGoodPct: windows.first?.usedPct,
            lastGoodAt: fetchedAt,
            sourceDescription: sourceDescription
        )
    }
}
