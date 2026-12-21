# Token Juice

Native macOS menu bar fuel gauge (Swift 6 + SwiftUI) that shows how much quota juice is left across your AI subscriptions and accounts — without running inference, refreshing OAuth tokens, or shipping telemetry.

## What it shows

- **Graphical menu bar indicator** (configurable in **Settings → General → Menu Bar Style**):
  - **Mono Ring** (default): segmented monochrome ring with one arc per active account; healthy arcs stay native monochrome and critical arcs light up coral with a center dot.
  - **Color Ring**: full-color emerald / amber / coral segmented ring.
  - **Fuel Bars**: compact vertical tank bars (monochrome when healthy, colored + pip on alerts).
  - **Fuel Arc**: bold open fuel arc with a critical-only numeric badge.
- **Auto-sizing popover summary**: collapsed per-account header with brand mark, nested window bars (`WK`, `7D`, `5H`, `MO`, `ROLL`, `VIBE`, `API`), elapsed-time pace tick, compressed `USED → PROJ` readout, dollar spend + budget caps for Mistral Vibe, and `RESET` countdown. Automatically expands to fit all accounts within the display's visible height.
- **Standalone Settings window**: drag-and-drop account ordering, inline display names and badge tags (`P` / `W`), per-account show/hide toggles, native folder picker for custom Claude Code / Codex config directories, API key or environment-variable credentials for remote providers, configurable poll interval (paused during macOS sleep), and **Start at login**.

## Supported providers

All quota checks are read-only and spend zero LLM tokens.

| Provider | Multi-account | How Token Juice reads usage |
|---|---|---|
| **Claude Code** | Yes (auto `~/.claude*` + custom folder picker) | Runs `claude -p "/usage" --output-format stream-json --no-session-persistence --safe-mode --strict-mcp-config --tools ""` per account (zero tokens, zero session files, zero Keychain reads by Token Juice). Add any `CLAUDE_CONFIG_DIR` folder in **Settings → + Add account**. Falls back to cached `.claude.json` if offline. |
| **Codex** | Yes (auto `~/.codex*` + custom folder picker) | Spawns `codex app-server --listen stdio://` per `CODEX_HOME` and calls `account/read` (`refreshToken: false`) + `account/rateLimits/read`. Add any `CODEX_HOME` folder in **Settings → + Add account**. Never reads or modifies `auth.json`. |
| **Gemini / Antigravity** | Local (`agy`, auto-hidden if not installed) | Queries a running local `agy` language server if present, otherwise runs `agy usage --json` directly (zero tokens). Automatically omitted if `agy` is not installed. |
| **Mistral Vibe** | Yes | Calls `GET https://api.mistral.ai/v1/billing/budget` using credentials from Settings (`config.json`), `MISTRAL_API_KEY` / `VIBE_API_KEY`, or macOS Keychain (`ai.mistral.vibe`). Displays both `VIBE` and `API` monthly budgets with dollar spend and caps. |
| **OpenCode Go** | Yes | Calls `GET https://opencode.ai/zen/go/v1/usage` using an API key configured in Settings or `OPENCODE_GO_API_KEY` (with optional `x-opencode-org-id` / `OPENCODE_GO_ORG_ID` override for workspace-scoped keys). |
| **Cursor** | Optional | Hidden unless explicitly added in `config.json`. |

> **Note on third-party integrations:** Token Juice relies on local provider CLIs and unofficial/undocumented quota endpoints that may change or break without notice.

## Pace & projection math

Each quota bar displays a vertical **elapsed-time pace tick** marking where usage would sit at a constant burn rate to hit `100%` right at window reset:

- Fill **left of the tick**: on pace to finish under quota.
- Fill **right of the tick**: burning faster than steady pace (`projected > 100%`).
- **Over pace** (amber): shown when `projected > 100%` without an imminent lockout (or `used ≥ 75%` / `projected ≥ 90%`).
- **Critical** (coral): **`near limit`** at `used ≥ 85%`, or **`hits wall`** when `projected > 100%`, `used ≥ 50%`, and projected time-to-wall is `< 24h`.
- Windows without a fixed duration (such as OpenCode Go's `ROLL` window) show current usage and reset countdown without extrapolating a projection.

## Requirements

- macOS 14 (Sonoma) or newer (Apple Silicon `arm64` for prebuilt release archives; universal/Intel builds from source)
- Swift 6.0+ / Xcode Command Line Tools (to build from source)

## Build & install

```bash
# Run unit tests
swift test

# Build and install to ~/Applications/TokenJuice.app
./scripts/build-app.sh --install

# Launch the menu bar app
open ~/Applications/TokenJuice.app
```

To start automatically on macOS login, open **Settings → General** and toggle **Start Token Juice at login** (manages `~/Library/LaunchAgents/dev.singularityhq.TokenJuice.plist`).

To package a versioned release archive with a SHA-256 checksum:

```bash
VERSION=0.2.0 BUILD_NUMBER=2 ./scripts/build-app.sh --zip
```

### Downloaded GitHub Releases (Gatekeeper)

Prebuilt `.zip` releases from GitHub Actions are ad-hoc signed and **not** Apple-notarized. On macOS 14/15, after moving `TokenJuice.app` to `~/Applications`, remove the download quarantine attribute before opening (or build from source above):

```bash
xattr -cr ~/Applications/TokenJuice.app
open ~/Applications/TokenJuice.app
```

## Configuration

User overrides, custom ordering, menu bar style, poll interval, custom Claude/Codex folder paths, and optional API keys for Vibe / OpenCode Go are stored atomically in:

```text
~/Library/Application Support/TokenJuice/config.json     (mode 0600)
~/Library/Application Support/TokenJuice/history.sqlite  (mode 0600, WAL time-series log)
```

Every successful live refresh appends a lightweight row per window to `history.sqlite` (`quota_samples` table — timestamps, usage/projection percentages, reset times, plan name, and Vibe dollar spend, with zero credentials) for future trend charts and ad-hoc SQL queries.

Token Juice runs with zero configuration out of the box for local CLI providers. Unconfigured remote providers stay hidden from the menu bar popover and remain available in **Settings**.

## Security & privacy

- **Read-only by design**: never refreshes OAuth tokens, never modifies CLI config or session histories, and never triggers paid model inference.
- **Ephemeral HTTP**: all network requests use `URLSessionConfiguration.ephemeral` (no URL cache, no cookies, strict timeouts).
- **Minimal subprocess environments**: child CLI processes receive an explicit allowlist of environment variables so unrelated API keys never leak.
- **No telemetry**: Token Juice makes no outbound requests except to the configured provider quota endpoints.

See [SECURITY.md](SECURITY.md) for the full security model and disclosure process.

## Trademarks & third-party assets

Token Juice is an independent open-source project and is **not affiliated with, endorsed by, or sponsored by** Anthropic, OpenAI, Google, Mistral AI, OpenCode, or Cursor.

Provider logo PNGs under `Sources/TokenJuice/Resources/logo-*.png` are trademarks and intellectual property of their respective owners, included solely to identify each user's configured tools, and are **excluded from the MIT License grant** in [LICENSE](LICENSE).

## License

Source code is licensed under the [MIT License](LICENSE). Third-party brand logos in `Sources/TokenJuice/Resources/` remain the property of their respective owners.
