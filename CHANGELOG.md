# Changelog

All notable releases of **Blueski** are documented in this file.

## [Unreleased]

- **Blueski for Windows:** A new app in `windows/` with the same features as the Mac app: the orb and drawer, push-to-talk and hands-free voice, four modes, routines and app notes, camera and window tracking, sound triggers, live voice, and the same brains except Apple Intelligence. See the [Windows guide](windows/README.md).
- **MCP server on Windows:** `blueski-mcp` reaches the Windows app over a named pipe that only the signed-in user can open.

## [V1.1.0]

- **Unleash mode & interactive pause/resume:** One-click Unleash toggle for zero-confirmation workflows, plus voice/text `pause`, read-only Q&A, mid-task steer, and `resume` keeping partially typed progress.
- **0 ms Live Scroll & expanded Tier-0 commands:** Mid-speech smooth ease-out pixel scrolling (`scrollSmooth`) with 10s Scroll Flow (`"more"`, `"up"`), chrome-safe retargeting without cursor warp, window tiling (`tile left/right`, `maximize`), hardware media keys, `copy link`, and multi-step `"rewind that"` (`ActionJournal`).
- **Continuous loop, Turn-1 speculation & OpenAI Realtime WebRTC:** Live changed-frame `ScreenCaptureKit` buffer (`LiveScreenFeed`), `SpeculativeEngine` Turn-1 draft buffering, duplicate-frame elision, missed-click red crosshair retries, immediate per-action receipts (`ActionExecutionReceipt`), and OpenAI Realtime WebRTC (`Opus` + `H.264` + DataChannel) with WebSocket fallback.
- **On-device pixel redaction & Two-Tier Safety Gate:** O(n) prefiltered `SecretRedactor` (PEM, Luhn cards, API keys) + `PromptInjectionScanner` black-bar pixel masking alongside `SemanticSafetyGate` / `Tier2SafetyChecker`.
- **Realtime latency optimizations:** Lowered live-frame resolution to `1024px @ 10 fps` and tuned JPEG encoding (`0.55–0.62` live, preserving `0.80` for camera photos), stripped stale images from older loop history, avoided repeating `FastActionDSL` system instructions on warm Antigravity ACP ticks, rotated warm Codex/ACP threads earlier (with idle pre-rotation for Codex) to prevent vision-token bloat, cancelled stale background `verifyOneShot` Codex turns whenever a new live user command arrives, capped `LiveScreenFeed.awaitSettledFrame` quiet-period waits inside the total timeout budget (`55 ms` quiet window), and avoided suppressing post-input screenshots on low-contrast UIs.
- **Unleash typing, quieter replies & clean captures:** Fixed `Goal.typingBlocker` falsely failing typing prompts and triggering a redundant recovery round when Unleash mode bypasses `typeVisible`, fixed the missing `unleashed` check in `captureObservation`'s detailed-frame guard, deduplicated `Needs attention` responses and kept short attention messages in the toast pill instead of reopening the drawer over the target window, tightened Codex's routine reply instruction, and excluded Blueski's own windows from full-display `MacTools` captures.
- **Reliability & dynamic discovery:** Added Codex turn/idle watchdogs, bounded redacted `stderr` diagnostics, fatal `error` notification handling, and unexpected-EOF recovery; added `MacTools.recordScreen` pipe draining + timeout; added structural screen-recording command parsing launching macOS's native Screenshot utility via LaunchServices; and replaced hardcoded CLI/app paths with login-shell `$PATH`, LaunchServices, and shallow `Contents/Resources` discovery.
- **Event-driven streaming, CLI compatibility & clean-room macOS upgrades:** Replaced `LiveScreenFeed`'s 18 ms polling wait with event-driven `FrameFeedCoordinator` (O(1) bounded backpressure, stale-frame rejection, instant privacy/error/cancel wakeups); added cached read-only `CLICapabilities` probing across Antigravity (`agy acp` clean cancel, permission-request reply, per-prompt image fallback), Claude Code (`--include-partial-messages` live step streaming + 4-turn rotation), and Codex (`request()` cancellation + typed `codex exec` fallback); added `ScreenVideoEncoder` (hardware VideoToolbox H.264 + Annex-B + RFC 6184 RTP packetizer + `LiveVideoTransport` hook), runtime-compiled `MetalInkOverlay` SDF glow/stroke rendering, event-driven `AXFocusObserver` in `WindowWatch`, `VoiceCues` earcons + reactive orb/pill audio metering, `SoundTriggers` dynamic `SoundAnalysis` rules, multi-display cursor hotspot/badge clamping, active-display screenshot-to-action coordinate mapping, and Unicode digit detection in `ReflexEngine`.
- **Homebrew Cask:** Added `Casks/blueski.rb` with automatic `com.apple.quarantine` cleanup on install.

## [V1.0.0]

First public release of Blueski for macOS (Swift + Rust MCP engine).

- **Floating orb and glass drawer:** Notch-anchored UI with `Option + Space` push-to-talk / expand, menu bar popover, and click-through Flying Companion halo.
- **Tested subscription CLIs:** Persistent Codex (`codex app-server`, including 2x Fast tier) and prewarmed Antigravity (`agy acp` with inline JPEG vision and chunk streaming), both without needing an API key.
- **Experimental / community-review providers:** Wired support for Claude Code, Gemini (and Gemini Live), OpenAI, OpenRouter, local Ollama / LM Studio / vLLM, and on-device Apple Intelligence.
- **Local fast path and Reflex cache:** Sub-50 ms OS dispatch for direct commands (open apps/sites, scroll, keyboard shortcuts, tab navigation, screenshots) and verified workflow replay (`ReflexEngine`) with 14-day expiry.
- **On-device speech and live Vision:** Apple Speech offline support, optional local MLX Whisper (`scripts/setup-stt.sh`), and local ~15 fps Apple Vision tracking for hands, fingers, faces, and live forehead/hand pinned badges.
- **Four modes and safety boundaries:** `Drive`, `Background`, `Guide` (draw HUD overlays without clicking), `Dry-run`, `Private Session`, double-`Esc` emergency stop, `InputGuard` takeover pause, `VisualPatchGuard` + confirmation pill, and `lstat()`-sandboxed `$HOME` file tools (`MacTools`).
- **Bundled Rust MCP server:** Standalone 15-tool `blueski-mcp` stdio server (`engine/src/main.rs`) with per-call approval and Unix domain socket verification (`agent.sock`).
