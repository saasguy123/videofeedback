# Contributing to Videofeedback

Thanks for contributing to Videofeedback!

## Local Development

Requirements:
- macOS 14.0+ (Apple Silicon recommended)
- Xcode 16+ / Swift 6 toolchain

```bash
swift build
swift test
./scripts/build-app.sh
```

## Guidelines

- Keep everything **100% local** — no cloud uploads, telemetry, or external AI API calls.
- Ensure `swift build` compiles with **zero warnings** under Swift 6 strict concurrency.
- Run `swift test` and verify all tests pass before opening a pull request.
- Never log typed keystrokes or inspect `AXSecureTextField` / password values.
