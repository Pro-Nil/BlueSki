# Blueski V1.0.0 · Agent and model connections

Blueski has two independent connections. An MCP host uses its own model to call Blueski desktop tools. Blueski's voice and text panel uses its selected model to plan its own actions. Changing one connection does not change the other.

These instructions use the Mac app's paths. For Windows, see [Register on Windows](#register-on-windows).

## Use from a harness

Open the Mac app and start a fresh session in your agent. Open **Settings → Privacy** (sliders button in the header) and ensure **Allow agent requests via MCP** is enabled. Start with the following prompt in the agent:

> Call blueski_status and tell me whether the desktop bridge is reachable. Do not request window contents.

Then bring a test window to the front. Ask the agent to use blueski_controls. Review the active app in Blueski before pressing Allow once. The request targets the app in front when the request arrives. A focus change can cancel it. A request expires after about 45 seconds. The client may have a shorter timeout. While Blueski is busy, in settings or listening for voice, agent calls are rejected. Stop the mic first.

The host receives an approved response and may send it to its own model provider. A client name is a claim, not proof of identity. Never approve a request you did not initiate. Any local process running as the same user can ask for approval. The bridge does not listen on a network port. No tool accepts arbitrary shell commands.

| Tool | Argument | Operation |
|---|---|---|
| blueski_point | x, y | Draws a circle without clicking, using window coordinates from 0 to 1000 |
| blueski_wait_for_change | none | Compares window frames locally for up to two seconds after approval and returns timing and changed bounds |
| blueski_status | none | Checks app connection without desktop data |
| blueski_page | none | Shares active app name, window title, focused role, and active browser URL |
| blueski_controls | none | Shares front app name and control labels with normalized `@(x,y)` coordinates |
| blueski_read | none | Shares recognized window text |
| blueski_snapshot | none | Shares one JPEG of the front window, possibly including hidden portions |
| blueski_open | app | Launches a named installed app |
| blueski_visit | url, browser? | Opens an HTTPS URL directly in the specified, active, or default browser |
| blueski_click | label | Presses one matching control, with an exact case-insensitive label |
| blueski_click_xy | x, y, button?, clicks? | Clicks normalized 0–1000 window coordinates (single/double, left/right) |
| blueski_drag | x1, y1, x2, y2, modifiers? | Clicks and drags between normalized 0–1000 window coordinates, optionally holding `shift`/`alt`/`cmd`/`ctrl`, and reports local canvas change bounds |
| blueski_type | text | Inserts literal single-line text into the focused field |
| blueski_key | shortcut | Sends a shortcut such as primary+a |
| blueski_scroll | direction | Scrolls up or down |

All tools except status require a local approval per call. Grant Accessibility for desktop controls and Screen Recording for snapshots and reading. A tool response can acknowledge input delivery without verifying the application’s final state. Do not rely on this preview for unattended work.

## Guided interaction

In Claude Code, Codex or Antigravity, try “Use blueski_controls to find Search and blueski_point to circle it without clicking.” Switch Blueski to Guide mode first to prevent input. To observe a transition, ask for blueski_wait_for_change and trigger the change after approval. A visual difference alone cannot establish task completion. A timeout means no detected change during that interval.

Run `python3 scripts/verify_clients.py --preview /path/to/Blueski.app/Contents/MacOS/blueski-mcp` with Python 3.11 or later to compare local registration paths and test discovery with simulated client handshakes. Without --preview, the script expects the installed app and bridge to be updated and running.

## Registration and removal

The bundled Rust bridge is version 0.10 (15 tools). The installed server command is `/Applications/Blueski.app/Contents/MacOS/blueski-mcp`. The app must be running to process requests. CLI registration is user-wide. For clients without an add command, adapt [app/Resources/mcp.example.json](../app/Resources/mcp.example.json) to their configuration. Restart a running client if necessary. Only stdio clients are supported. Web-only agents need a local client with stdio support.

```sh
bridge=/Applications/Blueski.app/Contents/MacOS/blueski-mcp
claude mcp add --scope user --transport stdio blueski -- "$bridge"
agy mcp add --type stdio blueski "$bridge"
codex mcp add blueski -- "$bridge"
```

To unregister, use the appropriate command.

```sh
claude mcp remove blueski -s user
agy mcp remove blueski
codex mcp remove blueski
```

### Register on Windows

Open Blueski and turn on **Settings → Automation → Allow requests over MCP**. The server is `blueski-mcp.exe`, beside `blueski.exe`. If you installed with `build.ps1 -Install`, register it like this in PowerShell:

```powershell
$bridge = "$env:LOCALAPPDATA\Programs\Blueski\blueski-mcp.exe"
claude mcp add --scope user --transport stdio blueski -- $bridge
codex mcp add blueski -- $bridge
```

The same page in Settings shows a ready-made entry for clients that use a JSON file, such as Claude Desktop. The commands to remove it are the same as above.

## Model selection

Click the sliders icon in the header and choose the **Brain** tab. Blueski remembers your last selected provider and model across launches (with optional API keys stored only in macOS Keychain — never in plaintext configs, MCP files, or source files). Stop voice mode before switching providers. Changing providers clears the prior conversation.

- **Subscription CLIs (no API key needed):**
  - **Antigravity** (`agy`): Persistent `agy acp` session with Accessibility, OCR, inline screenshots, and chunk streaming.
  - **Claude Code** (`claude`): Warm streaming CLI session with Set-of-Mark vision.
  - **Codex** (`codex app-server`): Persistent JSON-RPC daemon with warm Set-of-Mark vision, streaming text compose, and optional priority Fast tier.
- **Direct API providers (HTTPS with `NoRedirect`, optional Keychain storage):**
  - **Gemini** (`generativelanguage.googleapis.com`): SSE streaming action execution plus optional **Gemini Live** WebSocket (`x-goog-api-key` header) and opt-in native realtime audio + change-gated `~1 fps` vision.
  - **OpenRouter** (`openrouter.ai`): SSE streaming across frontier models plus optional **OpenRouter Realtime** WebSocket.
  - **OpenAI** (`api.openai.com`): Responses API SSE streaming with `store: false` and strict JSON Schema outputs.
- **Local & On-Device:**
  - **Local server** (`127.0.0.1`): Loopback-only auto-discovery for **Ollama** (`:11434`), **LM Studio** (`:1234`), and **vLLM** (`:8000`), plus optional **Pointer Lane** (`point_target`) in **Settings → Automation**. API keys for cloud providers are never attached to local requests.
  - **Apple**: On-device Apple Intelligence (`FoundationModels`) on macOS 26+ where supported — zero network billing.

Direct Tier-0 commands, Saved Routines, and verified Reflexes execute locally regardless of which AI brain is selected. MCP approval settings for external agents are independent of the panel's selected model.

## Engineering notes

Swift handles the macOS floating orb/drawer, Accessibility, ScreenCaptureKit/Vision, speech, camera, and AI providers. The Rust executable (`engine/src/main.rs`) handles stdio JSON-RPC, tool schemas, input validation (including Unicode Bidi filtering), and Unix domain socket transport (`~/Library/Application Support/Blueski/agent.sock`). The Mac app verifies peer UID ownership, enforces Private Session / Guide mode / `SafetyGuard` / secure-field checks, and prompts for per-call approval. On Windows the app in `windows/` does the same job in Rust, and the server connects over a named pipe restricted to the signed-in user.

Build with a recent Rust stable toolchain and Xcode / Swift Command Line Tools (macOS 15+ SDK; Apple Intelligence compiles automatically on macOS 26+ SDKs and Apple Vision image attachments on macOS 27+ SDKs). `./scripts/build.sh` automatically creates a stable local signing identity (`scripts/local-identity.sh`) in an isolated keychain so macOS keeps your Accessibility and Screen Recording grants across rebuilds. If an old Accessibility grant stops matching, remove only the old Blueski entry and re-enable the installed app. Never reset all macOS privacy permissions.

```sh
./scripts/build.sh
cargo test --locked --manifest-path engine/Cargo.toml
./scripts/bridge-test.sh
./scripts/test.sh --ui
./scripts/model-test.sh
```

The bridge tests use isolated socket and provider fixtures without paid requests. The model tests require compatible Apple Intelligence. On the development Mac, 500 warm tools/list exchanges in a Python stdio client had a median of 27.9 microseconds and 95th percentile of 30.3 microseconds. These numbers include client JSON processing and exclude model inference, approval and desktop actions. No comparison to an earlier Rust implementation or full agent speed is implied.

## References

The design draws on [OpenSky's provider choices](https://github.com/saadkamal/opensky#choose-a-connection). See [Claude Code MCP](https://code.claude.com/docs/en/mcp), [Antigravity MCP](https://antigravity.google/docs/mcp/), [Codex MCP](https://developers.openai.com/codex/mcp), [MCP discovery](https://modelcontextprotocol.io/specification/2026-07-28/server/discover), [OpenAI model listing](https://developers.openai.com/api/reference/resources/models/methods/list), [structured outputs](https://developers.openai.com/api/docs/guides/structured-outputs) and [vision](https://developers.openai.com/api/docs/guides/images-vision).
