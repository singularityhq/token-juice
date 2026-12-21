// CONTRACT — LaunchAtLogin
// GUARANTEES:
//   - Manages a per-user macOS LaunchAgent plist (`~/Library/LaunchAgents/<label>.plist`)
//     so Start at Login works reliably for unsigned / ad-hoc-signed OSS `.app` bundles.
//   - Writes plist atomically via temp file + replace; never runs `launchctl bootstrap`
//     (avoids spawning a duplicate instance while the app is already running).
//   - `setEnabled(false)` cleanly removes the plist without terminating the active process.

import Foundation

public struct LaunchAtLogin: Sendable {
    public static let defaultLabel = "dev.singularityhq.TokenJuice"

    public let label: String
    public let launchAgentsDir: URL

    public init(
        label: String = LaunchAtLogin.defaultLabel,
        launchAgentsDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents")
    ) {
        self.label = label
        self.launchAgentsDir = launchAgentsDir
    }

    public var plistURL: URL {
        launchAgentsDir.appendingPathComponent("\(label).plist")
    }

    public func isEnabled() -> Bool {
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              (dict["RunAtLoad"] as? Bool) == true,
              let args = dict["ProgramArguments"] as? [String],
              let first = args.first, !first.isEmpty else {
            return false
        }
        return true
    }

    public func registeredExecutablePath() -> String? {
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let args = dict["ProgramArguments"] as? [String] else {
            return nil
        }
        return args.first
    }

    public func setEnabled(_ enabled: Bool, executablePath: String) throws {
        let fm = FileManager.default
        if !enabled {
            if fm.fileExists(atPath: plistURL.path) {
                try fm.removeItem(at: plistURL)
            }
            return
        }

        try fm.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executablePath],
            "RunAtLoad": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua"
        ]

        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let tmp = launchAgentsDir.appendingPathComponent(".\(label).plist.tmp.\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tmp.path)
        if fm.fileExists(atPath: plistURL.path) {
            _ = try fm.replaceItemAt(plistURL, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: plistURL)
        }
    }

    /// Resolves the best executable path to register: prefers the running `.app` bundle,
    /// falling back to `~/Applications/TokenJuice.app` if run from a bare SwiftPM binary.
    public static func defaultExecutablePath(
        bundle: Bundle = .main,
        homeRoot: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        if bundle.bundleURL.pathExtension == "app", let exec = bundle.executablePath {
            return exec
        }
        let installedExec = homeRoot
            .appendingPathComponent("Applications/TokenJuice.app/Contents/MacOS/TokenJuice")
            .path
        if FileManager.default.isExecutableFile(atPath: installedExec) {
            return installedExec
        }
        return bundle.executablePath ?? installedExec
    }
}
