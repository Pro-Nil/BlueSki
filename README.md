<p align="center">
  <img src="assets/logo.png" width="108" alt="Blueski logo">
</p>

<h1 align="center">Blueski</h1>

<p align="center">
  Talk or type, and your computer does the work. A small native assistant for macOS (~9 MB, Swift and Rust) and Windows (Rust).
</p>

<p align="center">
  <a href="https://github.com/gvbytes/BlueSki/releases/tag/V1.0.0">Download V1.0.0</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="windows/README.md">Windows guide</a> ·
  <a href="#inside-blueski">Screenshots</a> ·
  <a href="#what-is-tested">What is tested</a> ·
  <a href="docs/BENCHMARKS.md">Benchmarks</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="docs/INTEGRATIONS.md">MCP setup</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

https://github.com/user-attachments/assets/5e3638f7-4983-4d76-8018-960926fdd03b

---

Blueski is a native macOS app built on AppKit/SwiftUI, ScreenCaptureKit, Apple Vision, Accessibility APIs, and a 15-tool Rust MCP server. There is no Electron wrapper and no Python needed just to run the app.

**On Windows**, Blueski is a separate app with the same features, written in Rust with UI Automation, Windows' own text recognition and a small WebView2 interface. It lives in [`windows/`](windows) and uses the same MCP server. Hold **Alt + Space** instead of Option + Space. The rest of this page describes the Mac app unless it says otherwise, and the [Windows guide](windows/README.md) lists what differs.

It sits under your notch (or top center) as a small orb. Hold **Option + Space**, say what you want, and let go. Simple things like opening apps/tabs, scrolling (`0 ms` partial smooth scroll + 10s scroll flow), snapping windows (`tile left`, `maximize`), volume/playback keys, copying links, or `"rewind that"` run locally right away without hitting a model. For harder tasks it keeps a live `ScreenCaptureKit` frame queue, streams actions line-by-line (plus buffered Turn-1 speculation), masks detected secrets/prompt injections before screenshots leave your Mac, and runs a Two-Tier safety check unless you turn on **Unleash**.

## What is tested

Right now I have only tested **Codex** (`codex app-server`) and **Antigravity** (`agy acp`) properly on my Mac, along with the local built-in commands and on-device live hand/face tracking.

**Claude Code** and the other providers wired into Settings (**Gemini**, **Gemini Live**, **OpenAI**, **OpenRouter**, **Ollama / LM Studio / vLLM**, and **Apple Intelligence**) are **not tested yet**. They build and pass offline unit/fixture checks, so any reviews, bug reports, or PRs if you test them on your own setup are very welcome.

**On Windows 11**, **Codex** and **Claude Code** have been tested with real accounts, along with the built-in commands, local Whisper speech and the desktop controls. **Antigravity**, **Gemini**, **OpenAI**, **OpenRouter**, local servers, real-account live voice, and a real microphone and camera are **not tested yet**.

## Inside Blueski

<table>
  <tr>
    <td width="50%"><img src="assets/screenshot-drawer.jpg" alt="Blueski orb and glass command drawer over Finder"></td>
    <td width="50%"><img src="assets/screenshot-settings.jpg" alt="Blueski Brain settings showing Antigravity, Claude Code, Codex, and API/local options"></td>
  </tr>
  <tr>
    <td align="center">Click the orb or tap Option + Space to open the command bar.</td>
    <td align="center">Switch between subscription CLIs (no API key), direct API keys, or local models.</td>
  </tr>
  <tr>
    <td width="50%" align="center"><img src="assets/windows-drawer.jpg" alt="Blueski orb and command drawer on Windows"></td>
    <td width="50%" align="center"><img src="assets/windows-settings.jpg" width="330" alt="Blueski Brain settings on Windows"></td>
  </tr>
  <tr>
    <td align="center">The drawer on Windows. Tap Alt + Space to open it.</td>
    <td align="center">The same brains and settings on Windows.</td>
  </tr>
</table>

## How it works

```mermaid
flowchart LR
    U[Voice or text] --> R{Local command or cached reflex?}
    R -->|Yes| D[Run directly on your computer]
    R -->|No| O[Read window controls, OCR and screen]
    O --> B[Chosen AI brain]
    B --> S[Safety check and mode gate]
    S --> D
    D -->|Fresh frame| V[Verify and cache repeatable steps]
```

### Four modes

- **Drive:** Moves the cursor, clicks, types, and sends shortcuts. Pauses right away if you move the mouse yourself, or stops completely if you press `Esc` twice.
- **Background:** Uses Accessibility directly on controls inside the target window without taking over your mouse pointer.
- **Guide:** Answers questions and draws floating highlight boxes, circles, arrows, or labels over a window without clicking anything.
- **Dry-run:** Shows the planned action so you can preview it without touching anything on screen.

Turn on **Private Session** (lock icon in the bar) whenever you do not want Blueski saving local reflexes, recent context, or per-app notes. Turn on **Unleash** when you want full unrestricted access without confirmation popups or redaction blocks.

## Supported brains

- **Subscription CLIs (no API key):** Codex (`codex app-server`), Antigravity (`agy acp`), Claude Code (`claude`)
- **API keys:** Gemini (including Gemini Live), OpenAI (Responses WebSocket + Realtime WebRTC `Opus`/`H.264`), OpenRouter
- **Local:** Ollama, LM Studio, vLLM, Apple Intelligence (Mac only, on macOS 26+ SDK builds)

## Voice, live tracking, and MCP

- **Voice stays on your Mac by default:** Uses on-device Apple Speech. If you want local Whisper instead, you can set it up with `scripts/setup-stt.sh`. On Windows, Whisper runs on your PC by default.
- **Live Vision tracking:** For requests like tracking fingers or pinning a floating label onto your forehead in a camera window, the model only picks a short rule once and Apple Vision handles the ~15 fps loop locally on your Mac. Windows uses MediaPipe, also locally.
- **15-tool Rust MCP server:** Bundled inside `Blueski.app` (`engine/src/main.rs`) so other MCP clients can inspect windows and run actions through the same permission and safety checks. See [docs/INTEGRATIONS.md](docs/INTEGRATIONS.md).

### Shortcuts

- **Hold `Option + Space`** (`Alt + Space` on Windows): Push-to-talk voice input
- **Tap `Option + Space`** (`Alt + Space` on Windows): Expand or collapse the drawer
- **Double-press `Esc`:** Emergency stop for any active run

## Download V1.0.0

These downloads are for macOS. There is no ready-made Windows download yet, so [build it from source](#windows).

### Recommended: Install via Homebrew Cask

If macOS blocks the direct DMG with an Apple verification warning, install via Homebrew instead:

```bash
brew tap gvbytes/blueski https://github.com/gvbytes/BlueSki
brew install --cask gvbytes/blueski/blueski
```

This pulls `Blueski-1.0.0-Mac.dmg`, installs `Blueski.app` into `/Applications`, and clears `com.apple.quarantine` so macOS lets it launch without Gatekeeper complaints. (To uninstall later: `brew uninstall --cask blueski`.)

### Direct DMG / ZIP

Prebuilt `.dmg` and `.zip` packages (with `SHA256SUMS.txt`) are attached to [V1.0.0 Releases](https://github.com/gvbytes/BlueSki/releases/tag/V1.0.0).

Because V1.0.0 is not notarized with a paid Apple Developer ID yet, browsers tag downloaded files with `com.apple.quarantine`. If you download the DMG manually, drag **Blueski.app** into `/Applications` and clear the flag once in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/Blueski.app
```

Alternatively, open it once, go to **System Settings -> Privacy & Security**, and click **Open Anyway** (or build locally from source below).

## Build from source

### macOS

Requires macOS 14+, Xcode / Swift Command Line Tools, and Rust (`cargo`). Tested on Apple Silicon.

```bash
git clone https://github.com/gvbytes/BlueSki
cd BlueSki

# Build Blueski.app and install it into /Applications
./scripts/install.sh --install-applications --open

# Or build right beside the repo without touching /Applications
./scripts/build.sh
open ../Blueski.app
```

When macOS asks for **Accessibility**, **Screen Recording**, **Microphone**, and **Speech Recognition**, grant them to **Blueski.app** (permissions given to Terminal or your editor do not apply to the app). To check everything from the command line:

```bash
/Applications/Blueski.app/Contents/MacOS/Blueski --doctor
```

Note on local signing: `./scripts/build.sh` creates a local signing identity (`scripts/local-identity.sh`) with Hardened Runtime so macOS keeps your permissions across rebuilds on your own Mac.

### Windows

Requires Windows 10 (build 19041) or later, Rust, Python, and the Visual Studio Build Tools with "Desktop development with C++".

```powershell
git clone https://github.com/gvbytes/BlueSki
cd BlueSki
.\windows\build.ps1 -Install
```

This adds Blueski to your Start menu. See the [Windows guide](windows/README.md) for everything else.

## Tests and benchmarks

```bash
./scripts/ci-check.sh
./scripts/test.sh --ui
./scripts/bridge-test.sh
./scripts/model-test.sh
./scripts/bench.sh
cargo test --locked --manifest-path engine/Cargo.toml
```

On Windows, run `.\windows\build.ps1 -Check`.

Details on local vs. live provider latency are in [docs/BENCHMARKS.md](docs/BENCHMARKS.md), and security boundaries are in [SECURITY.md](SECURITY.md).

## License

MIT. See [LICENSE](LICENSE).
