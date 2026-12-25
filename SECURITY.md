# Security & Privacy

Blueski controls macOS apps using Accessibility, Screen Recording, Microphone, and Camera permissions that you explicitly grant in System Settings. Treat it with the same care as any desktop automation tool.

This page describes the Mac app. [Blueski for Windows](#blueski-for-windows) follows the same rules, and its differences are listed at the end.

## Reporting a Vulnerability

Please report security issues privately using [GitHub Security Advisories](https://github.com/gvbytes/BlueSki/security/advisories/new) instead of opening a public issue. We aim to acknowledge reports within 72 hours and coordinate fixes prior to disclosure. Never include API keys, private recordings, personal screenshots, or local transcripts in public issues.

## Core Safeguards

**Keyboard shortcuts** use the same parser for voice, text, AI plans and MCP. Blueski normalizes aliases and modifier order before checking a shortcut. Auto permits routine navigation and common editing shortcuts. Unfamiliar shortcuts and those that may send, close or delete require approval. Blueski blocks Command-Q combinations and Command-Option-Escape combinations. Reviewed and denied shortcuts are excluded from learned routines. MCP requests still require local approval. Check the target app before approving because apps can customize their bindings.

- **Global Emergency Stop (`Esc` twice):** Pressing `Esc` twice within `0.85 s` from any app immediately cancels all in-flight actions, stops live audio/vision streams, and releases every held modifier key.
- **User Takeover Protection (`InputGuard`):** Moving your mouse (`> 14 px`) or typing during an active multi-step agent loop pauses automation immediately.
- **Visual Target Verification & Fail-Safe Confirmation (`ConfirmPill` + `VisualPatchGuard`):** Sensitive actions (purchases, checkout, delete, account changes, send shortcuts) and Ask-mode approvals show a floating non-activating confirmation pill with a `240×108` visual target crop, crosshair, and countdown that **auto-cancels** on timeout. Right before clicking, Blueski re-captures and verifies the target pixels haven't shifted underneath the cursor.
- **Password & Exclusion Protection:** `AXSecureTextField` inputs are strictly denied (`SafetyGuard`). Right-click **Vision** to exclude a bundle from window vision and OCR. This does not hide Accessibility labels, browser metadata, previously shared content or explicit full-screen captures. Live vision (`~1 fps`) fails closed when Accessibility focus is unknown, a secure field is focused, or a sensitive/excluded app is in front.
- **Four Execution Modes:** **Dry-run** previews visually without mutating the OS; **Guide** explains and draws overlays while refusing all mutations (including via MCP); **Background** acts through app-targeted AX without moving your cursor; **Drive** uses normal pointer/keyboard input.
- **Sandboxed File Tools (`MacTools`):** Built-in file/screenshot actions are restricted to `$HOME` via component-by-component `lstat()` traversal that blocks all symlinks (existing or dangling), hidden dotfiles (`.ssh`, `.aws`, `.env`, etc.), and `~/Library`. Opening files blocks executables, scripts, and `.app` bundles; text and clipboard reads pass through `SecretRedactor`.
- **No Telemetry, Keychain Storage & Redaction:** Timing logs stay strictly local at `~/Library/Logs/Blueski/timings.jsonl`. Optional API keys are stored in macOS Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), never written to plaintext configs, never placed in URL query strings, and scrubbed from error strings (`SecretRedactor`). Local MLX Whisper uses an authenticated loopback port. The optional whisper.cpp backend uses loopback without a session token.

## What Leaves Your Computer?

| Feature / Provider | What is sent & where | Stays on Mac? |
|---|---|---|
| **Built-in commands, Saved Routines & Reflexes** | Nothing sent to any model or server. Runtime `{param}` routine values are never persisted to disk. | Yes (100% local) |
| **Apple Speech / optional Whisper** | Apple Speech requests on-device recognition where supported. Otherwise speech may be processed by Apple. Whisper runs locally after setup and can fall back to Apple Speech. | Depends on device, language and fallback |
| **Apple Intelligence (`FoundationModels`)** | On-device Neural Engine text/action planning. | Yes (100% local) |
| **Ollama / LM Studio / vLLM (`127.0.0.1`)** | Text, controls, and window screenshots sent strictly to IPv4 loopback (`NoRedirect`). Disable cloud features in Ollama for full offline use. | Depends on server settings |
| **Optional Pointer Lane (`BLUESKI_POINTER_URL`)** | Target instruction and active window frame sent to the endpoint you configure. An environment token requires a matching BLUESKI_POINTER_URL origin. Loopback `http`/`ws` or TLS `https`/`wss` required (cleartext remote endpoints rejected by default). | Local or TLS server you choose |
| **Codex / Claude Code / Antigravity CLIs** | Active window screenshot, AX labels, OCR text, Per-App Notes (omitted in Private Session), and your request sent via your signed-in CLI. | Sent to your CLI provider |
| **OpenAI / OpenRouter / Gemini API** | Active window screenshot, AX/OCR context, Per-App Notes (omitted in Private Session), and request via HTTPS SSE streaming (no redirects). | Sent to selected API provider |
| **Gemini Live / OpenRouter Realtime (opt-in)** | Streams PCM16 microphone audio and change-gated `~1 fps` window frames after explicit one-time consent. Window sharing pauses automatically on sensitive/excluded screens; stop listening to end audio. | Sent to Google / OpenRouter |
| **Live tasks** | Your selected planner receives the task description. Local measurements process camera frames on this Mac. With per-session approval, visual interpretation can send up to 30 camera or window frames including retries plus the rolling state to the chosen model over two minutes. CLI providers may use temporary image files. Cancelling cannot recall frames already shared. | Depends on provider and approval |
| **Camera Vision (`CameraCapture`)** | Only when you explicitly invoke the camera; captures one frame, turns off the camera LED immediately, and sends that frame to your selected AI brain. | Sent to selected AI provider |
| **Update check** | No signing key is bundled in the source beta. A configured release can fetch and verify an Ed25519-signed manifest. The check does not install or validate a downloaded app. | Optional network request |
| **Private Session** | Clears rolling context and disables reflex learning and live media. Commands can still go to the selected model. Local timings and provider retention policies still apply. | Depends on provider |

## Local Data Files

Local files include the following items under `~/Library/Application Support/Blueski/`, `~/Library/Logs/Blueski/`, and `~/Library/Keychains/`:
- `reflexes.json` — navigation-only learned reflexes (`0600`, 14-day auto-expiry, zero typed payloads or secrets).
- `app-notes.json` — user-authored per-bundle tips (`0600`, secret-redacted).
- `routines.json` — user-authored workflow templates (`0600`, runtime parameters never saved).
- `agent.sock` — local user-only (`0600`) Unix domain socket for the bundled `blueski-mcp` bridge (peer UID verified on every connection).
- `stt/` — optional Local MLX Whisper virtual environment (`0700`) created only if you run `scripts/setup-stt.sh`.
- `signing-keychain.pass` & `~/Library/Keychains/blueski-signing.keychain-db` — optional isolated local code-signing keychain created by `scripts/local-identity.sh` for source builds (auto-locks after 5 minutes; removable anytime without touching your login keychain).
- `~/Library/Logs/Blueski/timings.jsonl` — local latency telemetry (numbers & build tags only, no prompts or screen text).

## Blueski for Windows

Windows does not ask before a desktop app reads other windows or sends input, so Blueski has that access as soon as you start it. Windows does have switches for the microphone and camera, in **Settings → Privacy & security**. An ordinary program cannot control apps that run as administrator, or the sign-in and permission screens.

- **Emergency stop, takeover and approvals** work as on the Mac: `Esc` twice, moving the mouse or typing, and a confirmation card with a picture of the target that cancels itself.
- **Keyboard watching:** a system-wide keyboard hook notices the talk key, `Esc` and takeover. It compares key codes only. Keys are never stored or sent.
- **Passwords:** password fields are never typed into or read, and no picture is kept while one has focus.
- **Excluded apps:** right-click **Vision** to leave an app out. On Windows this covers the whole window, including control names. Password managers are always left out. Unleash turns this off.
- **Files:** file tools stay inside your profile folder and refuse links, hidden items, `AppData` and special device names. Files that would run a program are not opened.
- **API keys** are kept in Windows Credential Manager and are never given to the interface.
- **MCP requests** are off until you turn them on in **Settings → Automation**. They arrive over a named pipe that only your Windows account can open, and that refuses connections from other computers. Each request still needs your approval.
- **Unleash** removes these confirmations and most limits. It stays on until you turn it off.

**What leaves your PC:** the table above applies, with these differences. Whisper runs on the PC. If you choose Windows speech instead, your voice goes to Microsoft. Camera tracking and sound triggers use MediaPipe and YAMNet on the PC. Building the app downloads the MediaPipe files, and the app downloads a speech model when you ask it to. Both are checked against fixed checksums.

**Local files** are in `%LOCALAPPDATA%\Blueski`:

- `settings.json`: your settings, without API keys.
- `reflexes.json`, `app-notes.json`, `routines.json` and `sound-triggers.json`: what you saved or Blueski learned.
- `timings.jsonl`: how long tasks took. It holds no prompts or screen text.
- `models`, `webview` and `workspace`: the speech model, the interface's own data, and temporary files for the AI tools.
