# Blueski for Windows: design

Approved 2026-12-25, with live voice added to the first version.

## Why

Blueski is a floating orb you talk or type to, and it works the computer for you. The Mac app is
about 30,000 lines of Swift on Apple-only frameworks. This port brings the same tool to a Windows 11 PC
for personal use.

## Goals

- Same orb, drawer, settings and tray presence as the Mac app.
- Hold Alt+Space to talk, tap it to open. The shortcut can be changed.
- Instant commands with no AI: apps, sites, scrolling, window snapping, media keys, screenshots, typing.
- AI tasks: read the window (controls, text, image), act, check the result, repeat.
- Brains: Codex first, then Claude Code, OpenAI, Gemini, OpenRouter and local servers.
- Voice: local Whisper push-to-talk, plus live two-way voice conversations.
- Four modes, confirmation popups, password-field blocking, secret masking, mouse-takeover pause, double-Esc stop.
- The same 15 MCP tools, with approval for each request.

## Scope

Changed on 2026-12-25: every Mac feature is ported. The only exceptions are Apple Intelligence, which exists only on
Apple devices, and importing keys from the older Bluesky Mac app. `windows/README.md` lists what differs.

## Must not happen

- An action lands in the wrong window or continues after the user takes over.
- Password fields are read, typed into or captured.
- API keys reach disk in plain text, logs, URLs or the web interface.
- The Mac app changes behaviour. Only `engine/` gains a Windows branch behind `cfg(windows)`.

## Approaches considered

| Approach | Trade-off |
|---|---|
| **Rust with a web-drawn interface (chosen)** | Small, reuses the Rust server, closely matches the glass look. |
| C# / WinUI | Strong Windows support, but needs .NET and a second language beside the Rust server. |
| Swift on Windows | Keeps the language, but none of the Apple frameworks exist there. |

## How the Mac parts map

| Mac | Windows |
|---|---|
| Accessibility API | UI Automation |
| ScreenCaptureKit | `PrintWindow` with full content, screen copy as fallback |
| Apple Vision OCR | `Windows.Media.Ocr` |
| CGEvent | `SendInput` |
| Keychain | Credential Manager |
| Apple Speech | whisper.cpp, `ggml-base.en.bin`, downloaded only when the user clicks Download |
| Unix socket `agent.sock` | Named pipe restricted to the current user |
| Command key in shortcuts | Ctrl, with Windows equivalents where the Mac chord differs |

## Live voice

- Providers: Gemini Live and OpenAI Realtime, both over WebSocket held by the Rust side so keys never enter the page.
- Microphone and playback run in the web view, which supplies echo cancellation, so the assistant does not hear itself.
- Speaking while it talks interrupts it and cancels running desktop steps.
- It can use the `desktop` tool. Every step goes through the same mode, safety and confirmation path as typed tasks.
- Needs an API key and a one-time consent, because audio and window images leave the PC.

## Left to the builder

Module layout, polling intervals, image sizes, exact styling within the Mac app's look.
