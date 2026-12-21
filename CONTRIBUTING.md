# Contributing to Token Juice

Contributions are welcome. Keep changes focused, minimal, and faithful to the core invariants below.

## Core invariants

1. **Read-only, zero inference**: provider implementations must never trigger LLM inference, spend user quota to measure quota, refresh OAuth tokens, or mutate CLI state/session files.
2. **No leaked secrets**: never log, print, or include tokens/API keys in crash messages, command-line arguments, or test fixtures.
3. **Hermetic tests**: `swift test` must pass offline without touching `$HOME`, Keychain, or external network endpoints. Put sanitized fixture payloads under `Tests/TokenJuiceCoreTests/Fixtures/`.
4. **Minimal subprocess environments**: any spawned CLI must use an explicit environment allowlist, non-blocking reads with a hard deadline, and `SIGTERM` → `SIGKILL` cleanup.

## Local development

```bash
# Run unit tests
swift test

# Build and test the .app bundle
./scripts/build-app.sh
open build/TokenJuice.app
```

## Pull requests

- Add or update unit tests in `Tests/TokenJuiceCoreTests/TokenJuiceCoreTests.swift` for any parser, projection, or config change.
- Confirm `swift test` and `./scripts/build-app.sh` succeed cleanly before opening a PR.
