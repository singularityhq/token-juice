// CONTRACT — KeychainCLI
// GUARANTEES:
//   - Reads macOS Keychain passwords strictly via Apple's signed `/usr/bin/security` subprocess.
//   - Never logs, persists, or passes secret values on command lines.
//   - Enforces a hard timeout so an unanswered Keychain prompt can never hang the store.
//   - Reaps the child via waitUntilExit() after clean EOF (does not race `process.isRunning`).

import Darwin
import Foundation

public enum KeychainCLI {
    public static func readGenericPassword(service: String, account: String? = nil, timeoutSeconds: TimeInterval = 3) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        var args = ["find-generic-password", "-s", service]
        if let account, !account.isEmpty {
            args.append(contentsOf: ["-a", account])
        }
        args.append("-w")
        process.arguments = args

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
                let grace = Date().addingTimeInterval(0.2)
                while process.isRunning && Date() < grace { usleep(15_000) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var output = Data()
        var reachedEOF = false
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        while Date() < deadline {
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let res = Darwin.poll(&pfd, 1, 150)
            if res < 0 { break }
            if res == 0 {
                if !process.isRunning { break }
                continue
            }
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(readFD, &buf, buf.count)
            if n <= 0 {
                reachedEOF = true
                break
            }
            output.append(contentsOf: buf[0..<n])
        }

        if !reachedEOF && process.isRunning { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let trimmed = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }
}
