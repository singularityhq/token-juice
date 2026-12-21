import AppKit
import SwiftUI
import UniformTypeIdentifiers
import TokenJuiceCore

@MainActor
final class AppModel: ObservableObject {
    @Published var snapshots: [AccountSnapshot] = []
    @Published var settingsSnapshots: [AccountSnapshot] = []
    @Published var currentConfig: AppConfig = AppConfig()
    @Published var selectedSnapshot: AccountSnapshot?
    @Published var isRefreshing = false
    @Published var configError: String?
    @Published var launchAtLogin: Bool = LaunchAtLogin().isEnabled()

    let store = QuotaStore()
    private let launchAgent = LaunchAtLogin()
    private var pollTask: Task<Void, Never>?
    private var pendingRefresh = false
    private var isSleeping = false
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    func start() {
        guard pollTask == nil else { return }
        registerSleepWakeObservers()
        pollTask = Task {
            while !Task.isCancelled {
                if !isSleeping {
                    await refresh()
                }
                let base = await store.currentConfig().pollIntervalSec
                let jitter = Double.random(in: -20...20)
                let delay = max(60, base + jitter)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func registerSleepWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.isSleeping = true }
        }
        wakeObserver = nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSleeping = false
                await self.store.reloadConfig()
                await self.refresh()
            }
        }
    }

    private func syncPublishedState() async {
        self.snapshots = await store.orderedSnapshots()
        self.settingsSnapshots = await store.allSnapshotsForSettings()
        self.currentConfig = await store.currentConfig()
        self.configError = await store.configLoadError()
        if let selId = selectedSnapshot?.id {
            self.selectedSnapshot = self.snapshots.first(where: { $0.id == selId })
        }
    }

    func refresh() async {
        if isRefreshing {
            pendingRefresh = true
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            if pendingRefresh {
                pendingRefresh = false
                Task { await self.refresh() }
            }
        }
        _ = await store.refreshAll(now: Date())
        await syncPublishedState()
    }

    func saveAccountOverride(id: String, label: String?, badgeTag: String?, hidden: Bool) async throws {
        let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBadge = badgeTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        try await store.setAccountOverride(
            id: id,
            override: AccountOverride(
                label: (cleanLabel?.isEmpty == false) ? cleanLabel : nil,
                badgeTag: cleanBadge,
                hidden: hidden
            )
        )
        await syncPublishedState()
    }

    func reorderAccount(draggedId: String, over targetId: String) async throws {
        guard draggedId != targetId else { return }
        var order = settingsSnapshots.map(\.id)
        guard let fromIdx = order.firstIndex(of: draggedId),
              let toIdx = order.firstIndex(of: targetId) else { return }
        let item = order.remove(at: fromIdx)
        order.insert(item, at: toIdx)
        try await store.setSortOrder(order)
        await syncPublishedState()
    }

    func resetSortOrder() async throws {
        try await store.resetSortOrder()
        await syncPublishedState()
    }

    func setPollInterval(_ seconds: TimeInterval) async throws {
        try await store.setPollInterval(seconds)
        await syncPublishedState()
    }

    func setMenuBarStyle(_ style: MenuBarStyle) async throws {
        try await store.setMenuBarStyle(style)
        await syncPublishedState()
    }

    var launchAtLoginDisplayPath: String {
        let execPath = launchAgent.registeredExecutablePath() ?? LaunchAtLogin.defaultExecutablePath()
        let appPath = execPath.components(separatedBy: "/Contents/MacOS/").first ?? execPath
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if appPath.hasPrefix(home) {
            return "~" + appPath.dropFirst(home.count)
        }
        return appPath
    }

    func refreshLaunchAtLoginState() {
        launchAtLogin = launchAgent.isEnabled()
    }

    func setLaunchAtLogin(_ enabled: Bool) throws {
        let execPath = LaunchAtLogin.defaultExecutablePath()
        try launchAgent.setEnabled(enabled, executablePath: execPath)
        launchAtLogin = launchAgent.isEnabled()
    }

    func testCredentials(provider: ProviderID, label: String, apiKey: String? = nil, orgId: String? = nil, envVar: String? = nil, filePath: String? = nil) async -> AccountSnapshot {
        await store.testCredentials(provider: provider, label: label, apiKey: apiKey, orgId: orgId, envVar: envVar, filePath: filePath)
    }

    func saveProvider(provider: ProviderID, label: String, apiKey: String? = nil, orgId: String? = nil, envVar: String? = nil, filePath: String? = nil, replacingId: String? = nil) async throws {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = cleanLabel.isEmpty ? provider.displayName : cleanLabel
        let cleanKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOrg = orgId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEnv = envVar?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPath = filePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedPath = cleanPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path }

        let existingEntry = replacingId.flatMap { id in
            currentConfig.entries(for: provider).first(where: { $0.id == id })
        }
        let resolvedKey: String? = (cleanEnv?.isEmpty == false)
            ? nil
            : ((cleanKey?.isEmpty == false) ? cleanKey : existingEntry?.apiKey)

        let entry = ProviderConfigEntry(
            providerId: provider,
            label: finalLabel,
            enabled: true,
            apiKey: resolvedKey,
            orgId: (provider == .openCodeGo && cleanOrg?.isEmpty == false) ? cleanOrg : nil,
            filePath: (provider == .claude || provider == .codex) ? (expandedPath ?? existingEntry?.filePath) : nil,
            envVar: (cleanEnv?.isEmpty == false) ? cleanEnv : nil
        )
        try await store.upsertConfigEntry(entry, replacingId: replacingId)
        await refresh()
    }

    func deleteProviderEntry(id: String) async throws {
        try await store.deleteConfigEntry(id: id)
        await refresh()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onLaunch: (() -> Void)?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        onLaunch?()
    }
}

private struct MenuBarLabelView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    let onAppearStart: () -> Void

    var body: some View {
        let icon = MenuBarIconRenderer.render(
            style: model.currentConfig.menuBarStyle,
            snapshots: model.snapshots,
            isDark: colorScheme == .dark
        )
        Image(nsImage: icon)
            .onAppear(perform: onAppearStart)
    }
}

@main
struct TokenJuiceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            PopoverRootView(model: model)
        } label: {
            MenuBarLabelView(model: model) {
                appDelegate.onLaunch = { model.start() }
                model.start()
            }
        }
        .menuBarExtraStyle(.window)

        Window("Token Juice Settings", id: "settings") {
            SettingsWindowView(model: model)
                .frame(minWidth: 660, minHeight: 480)
        }
        .defaultSize(width: 680, height: 500)
        .windowResizability(.contentMinSize)
    }
}

struct PopoverRootView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    private var surfaceBg: Color {
        colorScheme == .dark ? Color(red: 0.082, green: 0.098, blue: 0.114) : Color(red: 0.98, green: 0.985, blue: 0.99)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            Group {
                if let selected = model.selectedSnapshot {
                    DetailView(snapshot: selected, now: ctx.date) {
                        model.selectedSnapshot = nil
                    }
                    .frame(width: 416)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    SummaryView(model: model, now: ctx.date)
                        .frame(width: 416)
                }
            }
        }
        .background(surfaceBg)
    }
}

private struct ListHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct HeaderIconButton: View {
    let systemName: String
    let help: String
    var isSpinning: Bool = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if isSpinning {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.70)
                } else {
                    Image(systemName: systemName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hovered ? .primary : .secondary)
                }
            }
            .frame(width: 26, height: 26)
            .background(Color.primary.opacity(hovered ? 0.08 : 0))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovered = $0 }
    }
}

struct SummaryView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme
    let now: Date

    @State private var measuredListHeight: CGFloat = 0

    private var maxListHeight: CGFloat {
        let screenH = (NSApp.keyWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? 900
        return max(420, screenH - 160)
    }

    private func openSettingsWindow() {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "settings")
        NSApp.activate(ignoringOtherApps: true)
    }

    private var visibleSnapshots: [AccountSnapshot] {
        model.snapshots.filter { $0.status != .notConfigured }
    }

    private var criticalCount: Int {
        visibleSnapshots.filter { $0.status == .live && $0.severity == .critical }.count
    }
    private var warnCount: Int {
        visibleSnapshots.filter { $0.status == .live && $0.severity == .warning }.count
    }
    private var okCount: Int {
        visibleSnapshots.filter { $0.status == .live && ($0.severity == .ok || $0.severity == .watch) }.count
    }
    private var staleCount: Int {
        visibleSnapshots.filter { $0.status == .stale }.count
    }
    private var inactiveCount: Int {
        visibleSnapshots.filter { $0.status == .unknown || $0.status == .expired || $0.status == .cliNotRunning }.count
    }

    private var lastUpdatedText: String {
        if model.isRefreshing { return "Refreshing…" }
        guard let latest = visibleSnapshots.compactMap(\.fetchedAt).max() else {
            return "Waiting for data"
        }
        let age = max(0, now.timeIntervalSince(latest))
        if age < 45 { return "Updated just now" }
        return "Updated \(Projection.formatDuration(age)) ago"
    }

    private var accountListBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(visibleSnapshots.enumerated()), id: \.element.id) { idx, snap in
                if idx > 0 {
                    Divider()
                        .opacity(0.16)
                        .padding(.horizontal, 16)
                }
                AccountUnitView(snapshot: snap, now: now) {
                    model.selectedSnapshot = snap
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
            }
        }
        .padding(.bottom, 6)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: ListHeightKey.self, value: geo.size.height)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header with Token Juice app logo + compact status summary
            HStack(alignment: .center, spacing: 10) {
                if let appIcon = NSApp.applicationIconImage {
                    Image(nsImage: appIcon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 2, y: 1)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Token Juice")
                        .font(.system(size: 14, weight: .bold))

                    HStack(spacing: 5) {
                        if criticalCount > 0 {
                            Text("\(criticalCount) critical")
                                .foregroundStyle(Color(red: 0.93, green: 0.43, blue: 0.35))
                        }
                        if warnCount > 0 {
                            if criticalCount > 0 { Text("·").foregroundStyle(.secondary.opacity(0.55)) }
                            Text("\(warnCount) over pace")
                                .foregroundStyle(Color(red: 0.92, green: 0.68, blue: 0.25))
                        }
                        if okCount > 0 || (criticalCount == 0 && warnCount == 0) {
                            if criticalCount > 0 || warnCount > 0 { Text("·").foregroundStyle(.secondary.opacity(0.55)) }
                            Text("\(okCount) ok")
                                .foregroundStyle(Color(red: 0.24, green: 0.78, blue: 0.56))
                        }
                        if staleCount > 0 {
                            Text("·").foregroundStyle(.secondary.opacity(0.55))
                            Text("\(staleCount) stale")
                                .foregroundStyle(Color(red: 0.84, green: 0.65, blue: 0.30))
                        }
                        if inactiveCount > 0 {
                            Text("·").foregroundStyle(.secondary.opacity(0.55))
                            Text("\(inactiveCount) inactive")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.system(size: 10.5, weight: .medium))
                }

                Spacer()

                HStack(spacing: 4) {
                    HeaderIconButton(systemName: "arrow.clockwise", help: "Refresh quotas", isSpinning: model.isRefreshing) {
                        Task { await model.refresh() }
                    }
                    HeaderIconButton(systemName: "gearshape", help: "Settings") {
                        openSettingsWindow()
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider().opacity(0.28)

            if let cfgErr = model.configError {
                Text(cfgErr)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color(red: 0.93, green: 0.43, blue: 0.35))
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }

            if visibleSnapshots.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "gauge.with.dots.needle.33percent")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                    Text(model.isRefreshing ? "Discovering accounts…" : "No active accounts")
                        .font(.system(size: 13, weight: .semibold))
                    Button("Configure in Settings") { openSettingsWindow() }
                        .buttonStyle(.borderedProminent)
                    Spacer()
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                // Single compressed column header aligned with account rows
                HStack(spacing: 10) {
                    Spacer()
                    Text("USED → PROJ")
                        .frame(width: 88, alignment: .trailing)
                    Text("RESET")
                        .frame(width: 54, alignment: .trailing)
                }
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary.opacity(0.65))
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 4)

                // Auto-sizes cleanly to fit all accounts; activates scrolling only above maxListHeight.
                if measuredListHeight > maxListHeight {
                    ScrollView(.vertical, showsIndicators: true) {
                        accountListBody
                    }
                    .frame(height: maxListHeight)
                } else {
                    accountListBody
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().opacity(0.26)
            HStack(spacing: 10) {
                Text(lastUpdatedText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary.opacity(0.75))

                Spacer()

                Button {
                    openSettingsWindow()
                } label: {
                    Text("Settings")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary.opacity(0.45))

                Button {
                    NSApp.terminate(nil)
                } label: {
                    Text("Quit")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onPreferenceChange(ListHeightKey.self) { h in
            if abs(h - measuredListHeight) > 1 {
                measuredListHeight = h
            }
        }
    }
}

/// Collapsed, single-header account unit: `[official logo] Account Name` + nested `WK`/`7D`/`5H`/`PLAN`/`API` pace-tick bars.
struct AccountUnitView: View {
    let snapshot: AccountSnapshot
    let now: Date
    let onTap: () -> Void

    @State private var isHovered = false

    private func windowSeverity(_ w: WindowReading) -> Severity {
        w.severity(for: snapshot.status)
    }

    private func severityColor(_ sev: Severity, stale: Bool) -> Color {
        if stale { return Color(red: 0.84, green: 0.65, blue: 0.30) }
        switch sev {
        case .critical: return Color(red: 0.93, green: 0.43, blue: 0.35)
        case .warning: return Color(red: 0.92, green: 0.68, blue: 0.25)
        case .watch, .ok: return Color(red: 0.24, green: 0.78, blue: 0.56)
        }
    }

    @ViewBuilder
    private func statusBadge(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14))
            .clipShape(Capsule())
    }

    var body: some View {
        Button(action: onTap) {
            Group {
                if (snapshot.status == .live || snapshot.status == .stale), !snapshot.windows.isEmpty {
                    VStack(alignment: .leading, spacing: 5.5) {
                        // Single crisp account header line (strict 22pt icon column)
                        HStack(spacing: 10) {
                            BrandMarkView(
                                provider: snapshot.account.providerId,
                                badgeTag: snapshot.account.badgeTag,
                                boxSize: 22,
                                muted: snapshot.status == .stale
                            )

                            Text(snapshot.account.label)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if let plan = snapshot.planName, !plan.isEmpty {
                                Text(plan)
                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.primary.opacity(0.07))
                                    .clipShape(Capsule())
                            }

                            if snapshot.status == .stale, let age = snapshot.ageSeconds(relativeTo: now).map(Projection.formatDuration) {
                                statusBadge(text: "stale · \(age)", color: Color(red: 0.84, green: 0.65, blue: 0.30))
                            } else if snapshot.severity == .critical {
                                let badgeLabel = (snapshot.primaryWindow?.usedPct ?? 0) >= 85 ? "near limit" : "hits wall"
                                statusBadge(text: badgeLabel, color: Color(red: 0.93, green: 0.43, blue: 0.35))
                            } else if snapshot.severity == .warning && snapshot.isOverBeforeReset {
                                statusBadge(text: "over pace", color: Color(red: 0.92, green: 0.68, blue: 0.25))
                            }

                            Spacer()

                            if isHovered {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary.opacity(0.65))
                            }
                        }

                        // Nested quota bars aligned cleanly under the account name (22pt gutter)
                        VStack(spacing: 4.5) {
                            ForEach(snapshot.windows) { w in
                                let sev = windowSeverity(w)
                                let isStale = snapshot.status == .stale
                                let accent = severityColor(sev, stale: isStale)
                                let highlightNum = !isStale && (sev == .critical || sev == .warning)
                                let isSecondaryBar = (w.kind == .fiveHour || w.kind == .rolling)

                                VStack(alignment: .leading, spacing: 2.5) {
                                    HStack(spacing: 10) {
                                        Color.clear.frame(width: 22, height: 1)

                                        Text(w.displayTag)
                                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 34, alignment: .leading)
                                            .lineLimit(1)

                                        CapsuleMeterView(
                                            usedPct: w.usedPct,
                                            elapsedFraction: w.isRolledOver ? nil : w.elapsedFraction,
                                            status: snapshot.status,
                                            severity: sev,
                                            height: isSecondaryBar ? 5.5 : 8
                                        )
                                        .frame(maxWidth: .infinity)

                                        HStack(spacing: 3) {
                                            Text(Projection.formatPercent(w.usedPct, decimals: w.usedPct < 10 && w.usedPct > 0 ? 1 : 0))
                                                .fontWeight(highlightNum ? .semibold : .medium)
                                                .foregroundStyle(sev == .critical ? accent : .primary)
                                            if !w.isRolledOver, let p = w.projectedPct {
                                                Text("→")
                                                    .foregroundStyle(.secondary.opacity(0.55))
                                                Text(Projection.formatPercent(p))
                                                    .fontWeight(highlightNum ? .semibold : .regular)
                                                    .foregroundStyle(highlightNum ? accent : .secondary)
                                            }
                                        }
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .frame(width: 88, alignment: .trailing)

                                        Text(w.isRolledOver ? "now" : (w.resetsAt.map { Projection.formatDuration($0.timeIntervalSince(now)) } ?? "—"))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 54, alignment: .trailing)
                                    }

                                    if let budgetLine = w.formattedBudgetSummary {
                                        HStack(spacing: 10) {
                                            Color.clear.frame(width: 22, height: 1)
                                            Color.clear.frame(width: 34, height: 1)
                                            Text(w.formattedProjectedSpend.map { "\(budgetLine) · proj \($0)" } ?? budgetLine)
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(.secondary.opacity(0.75))
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else {
                    // Quiet single-line row for expired / CLI-off / unknown
                    let stateText: String = {
                        switch snapshot.status {
                        case .cliNotRunning: return "CLI not running"
                        case .expired:
                            if let lg = snapshot.lastGoodPct, let age = snapshot.ageSeconds(relativeTo: now).map(Projection.formatDuration) {
                                return "expired · last \(Projection.formatPercent(lg)) (\(age))"
                            }
                            return "expired"
                        case .unknown:
                            if let lg = snapshot.lastGoodPct, let age = snapshot.ageSeconds(relativeTo: now).map(Projection.formatDuration) {
                                return "\(snapshot.reason ?? "unknown") · last \(Projection.formatPercent(lg)) (\(age))"
                            }
                            return snapshot.reason ?? "unknown"
                        default: return snapshot.status.rawValue
                        }
                    }()

                    HStack(spacing: 10) {
                        BrandMarkView(provider: snapshot.account.providerId, badgeTag: snapshot.account.badgeTag, boxSize: 22, muted: true)
                        Text("\(snapshot.account.label) · \(stateText)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary.opacity(0.80))
                            .lineLimit(1)
                        Spacer()
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(isHovered ? 0.045 : 0))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

struct DetailView: View {
    let snapshot: AccountSnapshot
    let now: Date
    let onBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button(action: onBack) {
                    Label("Back", systemImage: "chevron.left")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                }
                .buttonStyle(.plain)
                Spacer()
                Text(snapshot.sourceDescription ?? snapshot.account.providerId.displayName)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                BrandMarkView(provider: snapshot.account.providerId, badgeTag: snapshot.account.badgeTag, boxSize: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(snapshot.account.label)
                        .font(.system(size: 17, weight: .bold))
                    Text([snapshot.planName, snapshot.status.rawValue].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if snapshot.windows.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(snapshot.reason ?? "No live quota windows")
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if let lg = snapshot.lastGoodPct, let age = snapshot.ageSeconds(relativeTo: now).map(Projection.formatDuration) {
                        Text("Last good: \(Projection.formatPercent(lg, decimals: 1)) · \(age) ago")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                ForEach(snapshot.windows) { w in
                    VStack(alignment: .leading, spacing: 6) {
                        Divider()
                        HStack {
                            Text(w.label)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                            if let budgetLine = w.formattedBudgetSummary {
                                Text("· \(budgetLine)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary.opacity(0.85))
                            }
                            Spacer()
                            Text(w.projectedPct.map { "\(Projection.formatPercent(w.usedPct, decimals: 1)) → \(Projection.formatPercent($0))" } ?? Projection.formatPercent(w.usedPct, decimals: 1))
                                .font(.system(size: 15, weight: .bold, design: .monospaced))
                        }
                        CapsuleMeterView(
                            usedPct: w.usedPct,
                            elapsedFraction: w.isRolledOver ? nil : w.elapsedFraction,
                            status: snapshot.status,
                            severity: w.severity(for: snapshot.status),
                            height: 8
                        )
                        HStack {
                            Text(w.isRolledOver ? "reset passed" : (w.resetsAt.map { "reset \(Projection.formatDuration($0.timeIntervalSince(now)))" } ?? "reset —"))
                            Spacer()
                            if let frac = w.elapsedFraction, !w.isRolledOver {
                                Text("pace \(Projection.formatPercent(frac * 100))")
                            }
                            if let age = snapshot.ageSeconds(relativeTo: now) {
                                Text("age \(Projection.formatDuration(age))")
                            }
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()
        }
        .padding(18)
    }
}

private struct AccountReorderDropDelegate: DropDelegate {
    let targetId: String
    @Binding var draggedId: String?
    let onMove: (String, String) -> Void

    func dropEntered(info: DropInfo) {
        guard let current = draggedId, current != targetId else { return }
        withAnimation(.easeInOut(duration: 0.14)) {
            onMove(current, targetId)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggedId = nil
        return true
    }
}

private enum SettingsSelection: Hashable {
    case general
    case account(String)
    case newProvider(ProviderID)
}

/// Sidebar Inspector Settings window (`680×500`): left draggable account list + right live inspector.
struct SettingsWindowView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var selection: SettingsSelection = .general
    @State private var draggedAccountId: String?
    @State private var saveError: String?

    private var sidebarBg: Color {
        colorScheme == .dark ? Color(red: 0.095, green: 0.108, blue: 0.125) : Color(red: 0.945, green: 0.950, blue: 0.960)
    }

    var body: some View {
        HStack(spacing: 0) {
            // ── Left Sidebar (238pt) ──
            VStack(alignment: .leading, spacing: 0) {
                // General row
                Button {
                    selection = .general
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 22, height: 22)
                            .background(Color.secondary.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        Text("General")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(selection == .general ? Color.accentColor.opacity(0.18) : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.top, 12)
                .padding(.bottom, 10)

                // ACCOUNTS header + Rescan + Auto/Custom sort toggle
                HStack(spacing: 6) {
                    Text("ACCOUNTS")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        Task { await model.refresh() }
                    } label: {
                        if model.isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.55)
                                .frame(width: 14, height: 14)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Rescan accounts & refresh quotas")

                    if !model.currentConfig.sortOrder.isEmpty {
                        Button("Auto sort") {
                            Task { try? await model.resetSortOrder() }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                    } else {
                        Text("Urgency")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 4)

                // Smooth live click+drag account list (ScrollView + onDrag/onDrop — no List/NSTableView tap conflict)
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(model.settingsSnapshots) { snap in
                            let isSelected = selection == .account(snap.id)
                            let isHidden = model.currentConfig.accountOverrides[snap.id]?.hidden == true
                            let isDragged = draggedAccountId == snap.id

                            HStack(spacing: 8) {
                                Image(systemName: "line.3.horizontal")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 11)

                                BrandMarkView(
                                    provider: snap.account.providerId,
                                    badgeTag: snap.account.badgeTag,
                                    boxSize: 22,
                                    muted: isHidden
                                )

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(snap.account.label)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                        .lineLimit(1)
                                        .opacity(isHidden ? 0.5 : 1.0)
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(statusColor(snap.status))
                                            .frame(width: 5.5, height: 5.5)
                                        Text(shortStatus(snap.status))
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Spacer(minLength: 2)

                                Button {
                                    let ov = model.currentConfig.accountOverrides[snap.id]
                                    Task {
                                        try? await model.saveAccountOverride(
                                            id: snap.id,
                                            label: ov?.label ?? snap.account.label,
                                            badgeTag: ov?.badgeTag ?? snap.account.badgeTag,
                                            hidden: !isHidden
                                        )
                                    }
                                } label: {
                                    Image(systemName: isHidden ? "eye.slash" : "eye")
                                        .font(.system(size: 11))
                                        .foregroundStyle(isHidden ? .tertiary : .secondary)
                                }
                                .buttonStyle(.plain)
                                .help(isHidden ? "Show in menu bar" : "Hide from menu bar")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .opacity(isDragged ? 0.45 : 1.0)
                            .contentShape(Rectangle())
                            .onTapGesture { selection = .account(snap.id) }
                            .onDrag {
                                draggedAccountId = snap.id
                                return NSItemProvider(object: snap.id as NSString)
                            }
                            .onDrop(
                                of: [UTType.text],
                                delegate: AccountReorderDropDelegate(
                                    targetId: snap.id,
                                    draggedId: $draggedAccountId,
                                    onMove: { fromId, toId in
                                        Task { try? await model.reorderAccount(draggedId: fromId, over: toId) }
                                    }
                                )
                            )
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                }

                Divider().opacity(0.4)

                // Sidebar footer: + Add account menu
                HStack {
                    Menu {
                        Button("Claude Code (Config Folder)") {
                            selection = .newProvider(.claude)
                        }
                        Button("Codex (Config Folder)") {
                            selection = .newProvider(.codex)
                        }
                        Divider()
                        Button("OpenCode Go (API Key)") {
                            selection = .newProvider(.openCodeGo)
                        }
                        Button("Mistral Vibe (API Key / Env)") {
                            selection = .newProvider(.vibe)
                        }
                    } label: {
                        Label("Add account", systemImage: "plus")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .frame(width: 240)
            .background(sidebarBg)

            Divider()

            // ── Right Live Inspector ──
            VStack(spacing: 0) {
                ScrollView {
                    Group {
                        switch selection {
                        case .general:
                            GeneralInspectorView(model: model, onError: { saveError = $0 })
                        case .account(let id):
                            if let snap = model.settingsSnapshots.first(where: { $0.id == id }) {
                                AccountInspectorView(
                                    model: model,
                                    snapshot: snap,
                                    onDeleted: { selection = .general },
                                    onError: { saveError = $0 }
                                )
                                .id(snap.id)
                            } else {
                                GeneralInspectorView(model: model, onError: { saveError = $0 })
                            }
                        case .newProvider(let prov):
                            NewProviderInspectorView(
                                model: model,
                                provider: prov,
                                onSaved: { savedId in selection = .account(savedId) },
                                onCancel: { selection = .general },
                                onError: { saveError = $0 }
                            )
                            .id(prov.rawValue)
                        }
                    }
                    .padding(22)
                }

                if let saveError {
                    Divider()
                    HStack {
                        Text(saveError)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color(red: 0.93, green: 0.43, blue: 0.35))
                        Spacer()
                        Button("Dismiss") { self.saveError = nil }
                            .buttonStyle(.plain)
                            .font(.system(size: 11))
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            model.refreshLaunchAtLoginState()
            if selection == .general, let first = model.settingsSnapshots.first {
                selection = .account(first.id)
            }
        }
        .onDisappear {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func statusColor(_ s: AccountStatus) -> Color {
        switch s {
        case .live: return Color(red: 0.24, green: 0.78, blue: 0.56)
        case .stale, .notConfigured: return Color(red: 0.90, green: 0.66, blue: 0.25)
        case .expired: return Color(red: 0.93, green: 0.43, blue: 0.35)
        default: return .secondary
        }
    }

    private func shortStatus(_ s: AccountStatus) -> String {
        switch s {
        case .live: return "live"
        case .stale: return "stale"
        case .cliNotRunning: return "off"
        case .expired: return "expired"
        case .notConfigured: return "key needed"
        default: return s.rawValue
        }
    }
}

private struct GeneralInspectorView: View {
    @ObservedObject var model: AppModel
    let onError: (String) -> Void

    private let pollOptions: [(label: String, sec: TimeInterval)] = [
        ("2m", 120), ("5m", 300), ("10m", 600), ("15m", 900)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 3) {
                Text("General")
                    .font(.system(size: 18, weight: .bold))
                Text("Polling, ordering, and read-only safety guarantees")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 8) {
                Text("MENU BAR STYLE")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Picker("Menu bar style", selection: Binding(
                    get: { model.currentConfig.menuBarStyle },
                    set: { style in
                        Task {
                            do { try await model.setMenuBarStyle(style) }
                            catch { onError("Could not update menu bar style") }
                        }
                    }
                )) {
                    ForEach(MenuBarStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)
                Text("Mono Ring keeps healthy arcs monochrome with coral alerts; Color Ring colors every arc; Fuel Bars shows vertical tank levels; Fuel Arc shows a compact gauge + critical count.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("STARTUP")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Toggle("Start Token Juice at login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { enabled in
                        do { try model.setLaunchAtLogin(enabled) }
                        catch { onError("Could not update login item") }
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12.5))
                Text("Launches \(model.launchAtLoginDisplayPath) via ~/Library/LaunchAgents.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("REFRESH INTERVAL")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    ForEach(pollOptions, id: \.sec) { opt in
                        let active = Int(model.currentConfig.pollIntervalSec) == Int(opt.sec)
                        Button(opt.label) {
                            Task {
                                do { try await model.setPollInterval(opt.sec) }
                                catch { onError("Could not update poll interval") }
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(active ? .accentColor : .secondary)
                    }
                }
                Text("Paused automatically during macOS sleep; jittered ±20s.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("ACCOUNT ORDER")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                HStack {
                    Text(model.currentConfig.sortOrder.isEmpty
                         ? "Automatic urgency (highest risk first)"
                         : "Custom pinned order (drag accounts in the sidebar)")
                        .font(.system(size: 12.5))
                    Spacer()
                    if !model.currentConfig.sortOrder.isEmpty {
                        Button("Reset to urgency") {
                            Task { try? await model.resetSortOrder() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("SECURITY & PRIVACY")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text("Read-only quota checks only. Never refreshes OAuth tokens, never triggers inference, and writes user API keys exclusively to config.json (mode 0600).")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().opacity(0.4)

            HStack {
                Button("Refresh all now") {
                    Task { await model.refresh() }
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Quit Token Juice") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.bordered)
            }
        }
    }
}

private func humanStatus(_ s: AccountStatus) -> (label: String, color: Color) {
    switch s {
    case .live: return ("Live", Color(red: 0.24, green: 0.78, blue: 0.56))
    case .loading: return ("Loading", .secondary)
    case .stale: return ("Stale", Color(red: 0.90, green: 0.66, blue: 0.25))
    case .cliNotRunning: return ("CLI off", .secondary)
    case .expired: return ("Expired", Color(red: 0.93, green: 0.43, blue: 0.35))
    case .notConfigured: return ("Not configured", Color(red: 0.90, green: 0.66, blue: 0.25))
    case .unknown: return ("Unknown", .secondary)
    }
}

private struct AccountInspectorView: View {
    @ObservedObject var model: AppModel
    let snapshot: AccountSnapshot
    let onDeleted: () -> Void
    let onError: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var draftLabel: String = ""
    @State private var draftBadge: String = ""
    @State private var draftHidden: Bool = false
    @State private var useEnv = false
    @State private var draftEnv = ""
    @State private var draftKey = ""
    @State private var draftOrg = ""
    @State private var revealKey = false
    @State private var testStatus: String?
    @State private var isTesting = false
    @FocusState private var nameFocused: Bool
    @FocusState private var tagFocused: Bool

    private var supportsKey: Bool {
        snapshot.account.providerId == .openCodeGo || snapshot.account.providerId == .vibe
    }

    private var cardBg: Color {
        colorScheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.03)
    }
    private var cardBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    private var subtitleText: String {
        let base = [snapshot.account.providerId.displayName, snapshot.planName].compactMap { $0 }.joined(separator: " · ")
        if snapshot.status == .notConfigured {
            return "\(base) · API key required"
        }
        if let src = snapshot.sourceDescription {
            return "\(base) · \(src)"
        }
        return base
    }

    var body: some View {
        let st = humanStatus(snapshot.status)
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(spacing: 12) {
                BrandMarkView(
                    provider: snapshot.account.providerId,
                    badgeTag: draftBadge.isEmpty ? nil : draftBadge,
                    boxSize: 38,
                    muted: draftHidden || snapshot.status == .notConfigured
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(draftLabel.isEmpty ? snapshot.account.label : draftLabel)
                        .font(.system(size: 17, weight: .bold))
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Circle().fill(st.color).frame(width: 6, height: 6)
                    Text(st.label)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(st.color)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(st.color.opacity(0.14))
                .clipShape(Capsule())
            }

            // Display card (auto-saves on blur/submit — zero extra Apply button)
            VStack(alignment: .leading, spacing: 12) {
                Text("DISPLAY")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Display name")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("Account name", text: $draftLabel)
                            .textFieldStyle(.roundedBorder)
                            .focused($nameFocused)
                            .onSubmit { saveDisplay() }
                            .onChange(of: nameFocused) { _, focused in if !focused { saveDisplay() } }
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Badge tag")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("P / W", text: $draftBadge)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 74)
                            .focused($tagFocused)
                            .onSubmit { saveDisplay() }
                            .onChange(of: tagFocused) { _, focused in if !focused { saveDisplay() } }
                    }
                }

                Divider().opacity(0.35)

                Toggle("Show in menu bar panel", isOn: Binding(
                    get: { !draftHidden },
                    set: { visible in
                        draftHidden = !visible
                        saveDisplay()
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12.5))
            }
            .padding(14)
            .background(cardBg)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(cardBorder, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            // Connection card
            VStack(alignment: .leading, spacing: 12) {
                Text("CONNECTION")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)

                if supportsKey {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Credential source")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker("Credential source", selection: $useEnv) {
                            Text("API Key").tag(false)
                            Text("Environment Variable").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 260)
                    }

                    if useEnv {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Variable name")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("e.g. VIBE_API_KEY", text: $draftEnv)
                                .textFieldStyle(.roundedBorder)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("API Key")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Group {
                                    if revealKey { TextField("Paste API key", text: $draftKey) }
                                    else { SecureField("Paste API key", text: $draftKey) }
                                }
                                .textFieldStyle(.roundedBorder)
                                Button {
                                    revealKey.toggle()
                                } label: {
                                    Image(systemName: revealKey ? "eye.slash" : "eye")
                                        .frame(width: 20)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help(revealKey ? "Hide key" : "Show key")
                            }
                        }
                    }

                    if snapshot.account.providerId == .openCodeGo {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Organization ID (optional)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("Optional override (x-opencode-org-id)", text: $draftOrg)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    HStack(spacing: 8) {
                        if let testStatus {
                            Text(testStatus)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(testStatus.hasPrefix("✓") ? Color(red: 0.24, green: 0.78, blue: 0.56) : Color(red: 0.93, green: 0.43, blue: 0.35))
                                .lineLimit(1)
                        }
                        Spacer()
                        Button(isTesting ? "Testing…" : "Test") {
                            let savedEntry = model.currentConfig.entries(for: snapshot.account.providerId).first(where: { $0.id == snapshot.id })
                            let keyToTest = draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? savedEntry?.apiKey : draftKey
                            Task {
                                isTesting = true
                                let res = await model.testCredentials(
                                    provider: snapshot.account.providerId,
                                    label: draftLabel.isEmpty ? snapshot.account.label : draftLabel,
                                    apiKey: keyToTest,
                                    orgId: draftOrg,
                                    envVar: useEnv ? draftEnv : nil
                                )
                                isTesting = false
                                if res.status == .live, let w = res.primaryWindow {
                                    testStatus = "✓ Live (\(Projection.formatPercent(w.usedPct, decimals: 1)))"
                                } else {
                                    testStatus = "× \(res.reason ?? res.status.rawValue)"
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(isTesting || (useEnv
                            ? draftEnv.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            : (draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (model.currentConfig.entries(for: snapshot.account.providerId).first(where: { $0.id == snapshot.id })?.apiKey?.isEmpty ?? true))))

                        Button("Save") {
                            Task {
                                do {
                                    try await model.saveProvider(
                                        provider: snapshot.account.providerId,
                                        label: draftLabel.isEmpty ? snapshot.account.label : draftLabel,
                                        apiKey: draftKey,
                                        orgId: draftOrg,
                                        envVar: useEnv ? draftEnv : nil,
                                        replacingId: snapshot.account.source == .config ? snapshot.id : nil
                                    )
                                    draftKey = ""
                                    testStatus = "✓ Saved"
                                } catch {
                                    onError("Could not save credentials")
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(useEnv
                            ? draftEnv.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            : (draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (model.currentConfig.entries(for: snapshot.account.providerId).first(where: { $0.id == snapshot.id })?.apiKey?.isEmpty ?? true)))
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(snapshot.sourceDescription ?? "Auto-discovered CLI")
                                    .font(.system(size: 12.5, weight: .semibold))
                                if let w = snapshot.primaryWindow {
                                    Text("\(Projection.formatPercent(w.usedPct, decimals: 1)) used\(w.projectedPct.map { " · projected \(Projection.formatPercent($0))" } ?? "")")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                } else if let reason = snapshot.reason {
                                    Text(reason)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Refresh") {
                                Task { await model.refresh() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if let homeDir = snapshot.account.homeDir, !homeDir.isEmpty {
                            let displayDir = shortenHomePath(homeDir)
                            HStack(spacing: 8) {
                                Image(systemName: "folder")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Text(displayDir)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                if snapshot.account.source == .config,
                                   (snapshot.account.providerId == .claude || snapshot.account.providerId == .codex) {
                                    Button("Change…") {
                                        if let picked = pickConfigDirectory(
                                            initialPath: homeDir,
                                            prompt: "Select \(snapshot.account.providerId.displayName) Config Folder"
                                        ) {
                                            Task {
                                                do {
                                                    try await model.saveProvider(
                                                        provider: snapshot.account.providerId,
                                                        label: draftLabel.isEmpty ? snapshot.account.label : draftLabel,
                                                        filePath: picked,
                                                        replacingId: snapshot.id
                                                    )
                                                } catch {
                                                    onError("Could not update config folder")
                                                }
                                            }
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }
            }
            .padding(14)
            .background(cardBg)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(cardBorder, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            if snapshot.account.source == .config {
                HStack {
                    Spacer()
                    Button("Remove account", role: .destructive) {
                        Task {
                            do {
                                try await model.deleteProviderEntry(id: snapshot.id)
                                onDeleted()
                            } catch {
                                onError("Could not remove account")
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .onAppear { sync() }
    }

    private func sync() {
        let ov = model.currentConfig.accountOverrides[snapshot.id]
        draftLabel = ov?.label ?? snapshot.account.label
        draftBadge = ov?.badgeTag ?? (snapshot.account.badgeTag ?? "")
        draftHidden = ov?.hidden ?? false
        if let entry = model.currentConfig.entries(for: snapshot.account.providerId).first(where: { $0.id == snapshot.id }) {
            draftOrg = entry.orgId ?? ""
            draftEnv = entry.envVar ?? ""
            useEnv = !(entry.envVar?.isEmpty ?? true)
        }
    }

    private func saveDisplay() {
        Task {
            do {
                try await model.saveAccountOverride(
                    id: snapshot.id,
                    label: draftLabel,
                    badgeTag: draftBadge,
                    hidden: draftHidden
                )
            } catch {
                onError("Could not save account display settings")
            }
        }
    }
}

private func shortenHomePath(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if path == home { return "~" }
    if path.hasPrefix(home + "/") {
        return "~" + path.dropFirst(home.count)
    }
    return path
}

@MainActor
private func pickConfigDirectory(initialPath: String? = nil, prompt: String) -> String? {
    let panel = NSOpenPanel()
    panel.title = prompt
    panel.prompt = "Select"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.showsHiddenFiles = true
    if let initialPath, !initialPath.isEmpty {
        let expanded = (initialPath as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        if FileManager.default.fileExists(atPath: url.path) {
            panel.directoryURL = url
        } else {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
    } else {
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
    }
    return panel.runModal() == .OK ? panel.url?.path : nil
}

private struct NewProviderInspectorView: View {
    @ObservedObject var model: AppModel
    let provider: ProviderID
    let onSaved: (String) -> Void
    let onCancel: () -> Void
    let onError: (String) -> Void

    @State private var label: String = ""
    @State private var useEnv = false
    @State private var envVar = ""
    @State private var apiKey = ""
    @State private var orgId = ""
    @State private var folderPath = ""
    @State private var reveal = false
    @State private var testStatus: String?
    @State private var isTesting = false

    private var isDirectoryProvider: Bool {
        provider == .claude || provider == .codex
    }

    private var invalid: Bool {
        if isDirectoryProvider {
            return folderPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if useEnv { return envVar.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var defaultLabelPlaceholder: String {
        switch provider {
        case .claude: return "e.g. Claude Work"
        case .codex: return "e.g. Codex Personal"
        default: return provider.displayName
        }
    }

    private var envVarHint: String {
        switch provider {
        case .claude: return "CLAUDE_CONFIG_DIR"
        case .codex: return "CODEX_HOME"
        default: return ""
        }
    }

    private func suggestedLabel(for path: String) -> String {
        let base = URL(fileURLWithPath: path).lastPathComponent
        let cleaned = base
            .replacingOccurrences(of: ".claude-", with: "")
            .replacingOccurrences(of: ".codex-", with: "")
            .replacingOccurrences(of: ".claude", with: "personal")
            .replacingOccurrences(of: ".codex", with: "default")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-_ "))
        let prefix = provider == .claude ? "Claude" : "Codex"
        return cleaned.isEmpty ? prefix : "\(prefix) \(cleaned)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                BrandMarkView(provider: provider, badgeTag: nil, boxSize: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add \(provider.displayName)")
                        .font(.system(size: 17, weight: .bold))
                    Text(isDirectoryProvider
                         ? "Pick any \(envVarHint) folder on your Mac"
                         : "Stored locally in config.json (mode 0600)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Display name")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField(defaultLabelPlaceholder, text: $label)
                        .textFieldStyle(.roundedBorder)
                }

                if isDirectoryProvider {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Config directory (\(envVarHint))")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField(provider == .claude ? "~/.claude-work" : "~/.codex-work", text: $folderPath)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                            Button("Choose Folder…") {
                                if let picked = pickConfigDirectory(
                                    initialPath: folderPath.isEmpty ? nil : folderPath,
                                    prompt: "Select \(provider.displayName) Config Folder"
                                ) {
                                    folderPath = shortenHomePath(picked)
                                    let current = label.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if current.isEmpty || current == provider.displayName {
                                        label = suggestedLabel(for: picked)
                                    }
                                    testStatus = nil
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                        Text(provider == .claude
                             ? "Hidden folders are shown in the picker. Passed as CLAUDE_CONFIG_DIR to `claude -p /usage`."
                             : "Hidden folders are shown in the picker. Passed as CODEX_HOME to `codex app-server`.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Picker("Auth", selection: $useEnv) {
                        Text("Paste API Key").tag(false)
                        Text("Environment Variable").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 260)

                    if useEnv {
                        TextField("ENV_VAR_NAME (e.g. VIBE_API_KEY)", text: $envVar)
                            .textFieldStyle(.roundedBorder)
                    } else {
                        HStack {
                            Group {
                                if reveal { TextField("API Key", text: $apiKey) }
                                else { SecureField("API Key", text: $apiKey) }
                            }
                            .textFieldStyle(.roundedBorder)
                            Button(reveal ? "Hide" : "Show") { reveal.toggle() }.controlSize(.small)
                        }
                    }

                    if provider == .openCodeGo {
                        TextField("Organization ID (optional, x-opencode-org-id)", text: $orgId)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }

            HStack(spacing: 8) {
                Button("Cancel") { onCancel() }
                    .buttonStyle(.bordered)
                Spacer()
                Button(isTesting ? "Testing…" : "Test") {
                    Task {
                        isTesting = true
                        let res = await model.testCredentials(
                            provider: provider,
                            label: label.isEmpty ? provider.displayName : label,
                            apiKey: isDirectoryProvider ? nil : apiKey,
                            orgId: isDirectoryProvider ? nil : orgId,
                            envVar: (!isDirectoryProvider && useEnv) ? envVar : nil,
                            filePath: isDirectoryProvider ? folderPath : nil
                        )
                        isTesting = false
                        if res.status == .live, let w = res.primaryWindow {
                            testStatus = "✓ Live — \(Projection.formatPercent(w.usedPct, decimals: 1)) used"
                        } else {
                            testStatus = "× \(res.reason ?? res.status.rawValue)"
                        }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(invalid || isTesting)

                Button("Add account") {
                    Task {
                        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
                        let finalLabel = trimmed.isEmpty ? provider.displayName : trimmed
                        do {
                            try await model.saveProvider(
                                provider: provider,
                                label: finalLabel,
                                apiKey: isDirectoryProvider ? nil : apiKey,
                                orgId: isDirectoryProvider ? nil : orgId,
                                envVar: (!isDirectoryProvider && useEnv) ? envVar : nil,
                                filePath: isDirectoryProvider ? folderPath : nil
                            )
                            apiKey = ""
                            orgId = ""
                            folderPath = ""
                            onSaved("\(provider.rawValue)::\(finalLabel)")
                        } catch {
                            onError("Could not save account")
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(invalid)
            }

            if let testStatus {
                Text(testStatus)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(testStatus.hasPrefix("✓") ? Color(red: 0.24, green: 0.78, blue: 0.56) : Color(red: 0.93, green: 0.43, blue: 0.35))
            }
        }
        .onAppear {
            label = isDirectoryProvider ? "" : provider.displayName
        }
    }
}
