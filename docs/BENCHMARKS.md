# Benchmarks

How fast Blueski runs on Apple Silicon, separating **reproducible offline engine measurements** (`./scripts/bench.sh`) from **live end-to-end provider runs** (`~/Library/Logs/Blueski/timings.jsonl`).

## Time to first action in V1.0.0

For instrumented runs, `firstDispatchMs` measures elapsed time from command submission to the first attempt to execute a desktop change. It excludes speech recognition. A recorded attempt can still fail or require approval. Runs without a desktop action can omit this field. Compare it with total time for the same request and provider.

The offline navigation benchmark measures only the cost of choosing the first step. It excludes opening the app, loading the destination and waiting for model output.

## Reproduce Offline Right Now

```bash
./scripts/build.sh
./scripts/bench.sh
```

No API keys, network calls, or screen mutations are required to reproduce the offline engine benchmarks.

## 1. Local Engine Micro-Benchmarks (Apple M5, macOS 27.2)

Measured with `./scripts/bench.sh` (`1,000` iterations per CPU/routing op and `200` iterations per image-diff op, Swift `-O` native binary):

| Operation | Iterations | Latency |
|---|---:|---:|
| Tier-0 compound command router (`Command.plan`) | 1,000 | `70.1 µs` |
| System-1 Reflex canonical match (`ReflexEngine`) | 1,000 | `202.6 µs` |
| `TaskVerifier.buildToolFeedback` summary builder | 1,000 | `0.8 µs` |
| `FrameGate` `256×160` luma change detection | 200 | `98.2 µs` |
| `LiveFrameFilter` static-frame skip | 200 | `52.9 µs` |
| `ModelRouter` 4-tier routing decision | 1,000 | `4.3 µs` |
| `PCM16Codec` VAD (`100 ms` audio chunk) | 1,000 | `0.2 µs` |
| `WAVEncoder` (`100 ms` audio chunk) | 1,000 | `0.2 µs` |
| Cold `--doctor` CLI startup | 1 | `83.0 ms` |

## 2. Footprint & Runtime Efficiency

| Metric | Measured (`V1.0.0`) |
|---|---:|
| Installed `.app` bundle (`Swift` + `Rust MCP`) | `~8.5 MB` |
| Release ZIP archive | `~3.2 MB` |
| Default extra runtimes required | `0 MB` (no Electron, no Python) |
| Live idle/ready RSS memory | `~125 MB` |
| Local MLX Whisper transcription (`whisper-base.en-mlx`, M5 Metal) | `43–58 ms` (`~86×` real-time) |

## 3. Live End-to-End Execution Timings (Apple M5, Real Desktop Runs)

From local `~/Library/Logs/Blueski/timings.jsonl` (real multi-app runs, not synthetic stubs):

| Execution Tier / Engine | Median (`p50`) | Notes |
|---|---:|---|
| Tier-0 Local Direct Commands | **`33–34 ms`** | Zero LLM, deterministic OS dispatch (`100%` ok) |
| System-1 Verified Reflex Replay | **`26 ms`** | Previously verified frontier workflows replayed locally (`100%` ok) |
| Warm Codex `app-server` (1-round foreground) | **`3.11 s`** | Zero-stall async verification saves `~8.0 s` vs blocking verify |
| Warm Codex `app-server` (multi-round desktop tasks, N=36) | `7.41 s` | Includes multi-step vision + post-action `FrameGate` observation |
| Streaming SSE (`OpenAI` / `OpenRouter` / `Gemini` / `Ollama`) | First action dispatches on step-1 closing `}` | Acts while LLM continues streaming subsequent steps |
| Live Turn Interruption (`Esc ×2` / barge-in) | **`< 25 ms`** | Monotonic-epoch `LiveToolTracker` cancels pending tool tasks |

> **Methodology note:** Cloud AI latencies depend heavily on upstream provider speed, network RTT, screenshot resolution, and task complexity. Always distinguish offline engine timings from live provider benchmarks.
