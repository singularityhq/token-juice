# Security Policy

## Security model

Token Juice is designed to minimize credential exposure on developer machines:

- **No OAuth token handling for CLI providers**: Claude Code (`claude -p "/usage"`), Codex (`codex app-server`), and Antigravity (`agy`) are queried through their own local CLIs with minimal environment allowlists and strict timeouts.
- **Mistral Vibe Keychain lookup**: when no API key is configured in `config.json` or environment variables (`MISTRAL_API_KEY` / `VIBE_API_KEY`), `VibeProvider` checks macOS Keychain via `/usr/bin/security` for Mistral Vibe's own entry (`service: ai.mistral.vibe`, `account: MISTRAL_API_KEY`) in memory only and never copies or logs the value.
- **Strict config file permissions**: `~/Library/Application Support/TokenJuice/config.json` is written atomically via temporary file with POSIX mode `0600`. Corrupt config files fail closed and are never silently overwritten.
- **Ephemeral network sessions**: remote API checks (Mistral Vibe, OpenCode Go) use `URLSessionConfiguration.ephemeral` with caching and cookies disabled.
- **No secret logging**: credentials are never printed to stdout/stderr or persisted in logs.

## Reporting a vulnerability

If you discover a security issue, please do **not** open a public issue. Use GitHub's private Security Advisory reporting for this repository, or contact the maintainer directly. Include reproduction steps and affected versions.
