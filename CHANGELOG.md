# Changelog

All notable releases of **Blueski** are documented in this file.

## [Unreleased]

- **Unleash mode & interactive pause/resume:** One-click Unleash toggle for zero-confirmation workflows, plus voice/text `pause`, read-only Q&A, mid-task steer, and `resume` keeping partially typed progress.
- **0 ms Live Scroll & expanded Tier-0 commands:** Mid-speech smooth ease-out pixel scrolling (`scrollSmooth`) with 10s Scroll Flow (`"more"`, `"up"`), chrome-safe retargeting without cursor warp, window tiling (`tile left/right`, `maximize`), hardware media keys, `copy link`, and multi-step `"rewind that"` (`ActionJournal`).
- **Continuous loop, Turn-1 speculation & OpenAI Realtime WebRTC:** Live changed-frame `ScreenCaptureKit` buffer (`LiveScreenFeed`), `SpeculativeEngine` Turn-1 draft buffering, duplicate-frame elision, missed-click red crosshair retries, immediate per-action receipts (`ActionExecutionReceipt`), and OpenAI Realtime WebRTC (`Opus` + `H.264` + DataChannel) with WebSocket fallback.
- **On-device pixel redaction & Two-Tier Safety Gate:** O(n) prefiltered `SecretRedactor` (PEM, Luhn cards, API keys) + `PromptInjectionScanner` black-bar pixel masking alongside `SemanticSafetyGate` / `Tier2SafetyChecker`.
- **Latency & Codex cleanup:** Disabled recursive MCP/plugin loading inside Codex helper threads, removed duplicate post-action screen-settle waits, and parallelized AX scanning with Vision OCR.

## [V1.0.0]

First public release of Blueski for macOS (Swift + Rust MCP engine).

- **Floating orb and glass drawer:** Notch-anchored UI with `Option + Space` push-to-talk / expand, menu bar popover, and click-through Flying Companion halo.
- **Tested subscription CLIs:** Persistent Codex (`codex app-server`, including 2x Fast tier) and prewarmed Antigravity (`agy acp` with inline JPEG vision and chunk streaming), both without needing an API key.
- **Experimental / community-review providers:** Wired support for Claude Code, Gemini (and Gemini Live), OpenAI, OpenRouter, local Ollama / LM Studio / vLLM, and on-device Apple Intelligence.
- **Local fast path and Reflex cache:** Sub-50 ms OS dispatch for direct commands (open apps/sites, scroll, keyboard shortcuts, tab navigation, screenshots) and verified workflow replay (`ReflexEngine`) with 14-day expiry.
- **On-device speech and live Vision:** Apple Speech offline support, optional local MLX Whisper (`scripts/setup-stt.sh`), and local ~15 fps Apple Vision tracking for hands, fingers, faces, and live forehead/hand pinned badges.
- **Four modes and safety boundaries:** `Drive`, `Background`, `Guide` (draw HUD overlays without clicking), `Dry-run`, `Private Session`, double-`Esc` emergency stop, `InputGuard` takeover pause, `VisualPatchGuard` + confirmation pill, and `lstat()`-sandboxed `$HOME` file tools (`MacTools`).
- **Bundled Rust MCP server:** Standalone 15-tool `blueski-mcp` stdio server (`engine/src/main.rs`) with per-call approval and Unix domain socket verification (`agent.sock`).
