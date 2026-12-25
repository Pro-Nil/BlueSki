# Contributing to Blueski

Thanks for your interest in contributing to **Blueski**!

## Prerequisites

- **macOS 14+** (Apple Silicon recommended; Intel supported via standard Swift/Rust targets)
- **Xcode / Swift Command Line Tools** (`xcode-select --install`; builds on macOS 15+ SDKs, with Apple Intelligence automatically enabled on macOS 26+ SDKs and Apple Vision image attachments on macOS 27+ SDKs)
- **Rust stable toolchain** (`cargo`, `rustfmt`, `clippy` via [rustup.rs](https://rustup.rs))

For the Windows app you need Windows 10 (build 19041) or later, Rust, Python, and the Visual Studio Build Tools with "Desktop development with C++". You don't need a Mac.

## Local Development Workflow

```bash
# 1. Build Blueski.app + bundled blueski-mcp Rust server
./scripts/build.sh

# 2. Run the full verification suite
./scripts/ci-check.sh
cargo fmt --manifest-path engine/Cargo.toml -- --check
cargo clippy --locked --manifest-path engine/Cargo.toml --all-targets -- -D warnings
cargo test --locked --manifest-path engine/Cargo.toml
./scripts/test.sh --ui
./scripts/bridge-test.sh
```

If you are developing on a Mac with Apple Intelligence enabled, you can also run:

```bash
./scripts/model-test.sh
```

### Windows

```powershell
.\windows\build.ps1 -Check     # unit tests for the app and the MCP server
.\windows\build.ps1            # build into windows\dist
```

Tests that drive a real window or use your own AI accounts are listed in the [Windows guide](../windows/README.md#tests).

The code is split into `core` (rules with no Windows calls), `win` (Windows itself), `brain` and `voice` (AI services), and `ui` (the interface). Every action must go through `Session::act` in `windows/src/session.rs`, which applies the modes, safety checks and approvals.

## Coding & Security Guidelines

- **Zero hardcoded personal paths or secrets:** `./scripts/ci-check.sh` fails on `/Users/<name>/` paths, merge markers, or API/private keys.
- **No `Info.plist` or signing identity hacks:** Never weaken Hardened Runtime entitlements (`app/Resources/Blueski.entitlements`) or bypass macOS TCC permissions.
- **Preserve fail-closed safeguards:** All desktop and file mutations must go through `SafetyGuard`, `MacTools.resolveSafePath`, and execution-mode checks (`Dry-run` / `Guide` / `Background` / `Drive`). Password fields (`AXSecureTextField`) and excluded bundles must remain strictly protected.
- **Redact error strings:** Any provider, CLI, or file error surfaced to UI or logs must pass through `SecretRedactor`.
- **Add regression tests:** Add unit tests to `tests/Tests.swift`, `tests/VoiceTests.swift`, `tests/BridgeTests.swift`, or `engine/src/main.rs` for every bug fix or new feature. Windows tests sit beside the code in `windows/src`.

## Pull Request Process

1. Fork the repository and create a focused branch from `main`.
2. Make sure `./scripts/ci-check.sh`, `./scripts/test.sh`, `./scripts/bridge-test.sh`, and Rust `fmt` / `clippy` / `test` all pass cleanly. For Windows-only changes, run `build.ps1 -Check` instead of the Mac scripts.
3. Fill out the PR template clearly describing what changed, why, and how you tested it.

## Security Reports

Please do **not** open public issues for security vulnerabilities. Follow [SECURITY.md](../SECURITY.md) instead.
