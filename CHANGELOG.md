# Changelog

All notable changes to Token Juice are documented here.

## [0.2.0] - 2026-12-21

### Added
- Native macOS 14+ SwiftUI menu bar app (`TokenJuice.app`) and `TokenJuiceCore` Swift 6 library.
- Multi-account **Claude Code** tracking via headless `claude -p "/usage" --output-format stream-json --no-session-persistence` (zero tokens, zero session writes, zero Keychain reads), with auto-discovery for `~/.claude*` and custom folder selection in Settings.
- Multi-account **Codex** tracking via `codex app-server --listen stdio://` (`refreshToken: false`), with auto-discovery for `~/.codex*` and custom folder selection in Settings.
- **Gemini / Antigravity** tracking via local `agy` language server with automatic fallback to `agy usage --json` (hidden automatically when `agy` is not installed).
- **Mistral Vibe** tracking with separate `VIBE` and `API` monthly budgets, dollar spend, budget caps, and projected spend.
- **OpenCode Go** tracking via ephemeral HTTPS (`Authorization: Bearer` with optional `x-opencode-org-id` override).
- Four menu bar icon styles in **Settings → General**: **Mono Ring** (default), **Color Ring**, **Fuel Bars**, and **Fuel Arc**.
- Elapsed-time pace tick on quota bars, honest severity gating (`near limit`, `hits wall`, `over pace`), rollover/staleness guards, and dynamic screen-aware popover height.
- Standalone Sidebar Inspector Settings window with drag-to-reorder accounts, inline display names/tags, visibility toggles, rescan button, live credential/folder testing, and **Start at login** (`~/Library/LaunchAgents`).
- Append-only SQLite time-series logger (`~/Library/Application Support/TokenJuice/history.sqlite`, WAL mode, `0600`) recording live quota readings for future trend views.
- Account plan pill detection for Codex (`Pro`, `Plus`, `Team`, etc.), Claude Code (`Max 5x`, `Max 20x`, `Pro`, `Team`, `Enterprise`), and Mistral Vibe (`Pro`, `Team`, `Student`, `Free`, `Code Enterprise`, `PAYG API`).
- Custom app icon (`AppIcon.icns`) and provider brand marks.
