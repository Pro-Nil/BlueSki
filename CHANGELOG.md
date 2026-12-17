# Changelog

All notable releases of **Blueski** are documented in this file.

## [V1.0.0]

First public release of Blueski for macOS (Swift + Rust MCP engine).

- **Floating orb and glass drawer:** Notch-anchored UI with `Option + Space` push-to-talk / expand, menu bar popover, and click-through Flying Companion halo.
- **Tested subscription CLIs:** Persistent Codex (`codex app-server`, including 2x Fast tier) and prewarmed Antigravity (`agy acp` with inline JPEG vision and chunk streaming), both without needing an API key.
- **Experimental / community-review providers:** Wired support for Claude Code, Gemini (and Gemini Live), OpenAI, OpenRouter, local Ollama / LM Studio / vLLM, and on-device Apple Intelligence.
- **Local fast path and Reflex cache:** Sub-50 ms OS dispatch for direct commands (open apps/sites, scroll, keyboard shortcuts, tab navigation, screenshots) and verified workflow replay (`ReflexEngine`) with 14-day expiry.
- **On-device speech and live Vision:** Apple Speech offline support, optional local MLX Whisper (`scripts/setup-stt.sh`), and local ~15 fps Apple Vision tracking for hands, fingers, faces, and live forehead/hand pinned badges.
- **Four modes and safety boundaries:** `Drive`, `Background`, `Guide` (draw HUD overlays without clicking), `Dry-run`, `Private Session`, double-`Esc` emergency stop, `InputGuard` takeover pause, `VisualPatchGuard` + confirmation pill, and `lstat()`-sandboxed `$HOME` file tools (`MacTools`).
- **Bundled Rust MCP server:** Standalone 15-tool `blueski-mcp` stdio server (`engine/src/main.rs`) with per-call approval and Unix domain socket verification (`agent.sock`).
