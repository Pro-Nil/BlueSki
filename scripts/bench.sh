#!/bin/bash
# Real-world latency & local routing benchmark for Blueski
# 1) Summarizes live 6-clock telemetry from ~/Library/Logs/Blueski/timings.jsonl (All-Time + Latest Build)
# 2) Runs an offline micro-benchmark of Tier-0 routing, ModelRouter, ReflexEngine, FrameGate, LiveFrameFilter, PCM16Codec, and TaskVerifier
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SRC="$ROOT/app/Sources"

LOG="$HOME/Library/Logs/Blueski/timings.jsonl"
echo "=== 1. Live 6-Clock Telemetry Report ($LOG) ==="
if [ ! -f "$LOG" ]; then
    echo "No live timings recorded yet. Run a few tasks in Blueski, then re-run ./scripts/bench.sh."
elif ! command -v python3 >/dev/null 2>&1; then
    echo "python3 not found; skipping live telemetry summary (offline micro-benchmark below still runs)."
else
python3 - "$LOG" <<'PY'
import json, os, sys, statistics
from collections import defaultdict

path = sys.argv[1]
if not os.path.exists(path):
    print("No live timings recorded yet. Run a few tasks in Blueski, then re-run ./scripts/bench.sh.")
    sys.exit(0)

rows = []
with open(path) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except Exception:
            pass

if not rows:
    print("Telemetry log exists but has 0 valid entries.")
    sys.exit(0)

def pct(vals, p):
    if not vals:
        return 0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(round((p / 100.0) * (len(s) - 1)))))
    return s[idx]

def report(title, subset):
    by_key = defaultdict(list)
    for r in subset:
        by_key[(r.get("engine", "unknown"), r.get("mode", "Drive"), r.get("tier") or "-")].append(r)
    print(f"{title} ({len(subset)} runs):")
    print(f"{'Engine / Mode':<22} {'Tier':<13} {'N':>3} {'Obs p50':>7} {'Inf p50':>7} {'Disp p50':>8} {'Setl p50':>8} {'Tot p50':>8} {'Tot p95':>8} {'Ver%':>5}")
    for (eng, mode, tier), grp in sorted(by_key.items()):
        obs = [r.get("observeMs", 0) for r in grp]
        inf = [r.get("inferMs", 0) for r in grp]
        dsp = [r.get("dispatchMs", 0) for r in grp]
        stl = [r.get("settleMs", 0) for r in grp]
        tot = [r.get("totalMs", 0) for r in grp]
        ver = 100.0 * sum(1 for r in grp if r.get("ok")) / len(grp)
        label = f"{eng} ({mode})"
        print(f"{label:<22} {tier:<13} {len(grp):>3} {pct(obs,50):>5}ms {pct(inf,50):>5}ms {pct(dsp,50):>6}ms {pct(stl,50):>6}ms {pct(tot,50):>6}ms {pct(tot,95):>6}ms {ver:>4.0f}%")
        first = [r["firstDispatchMs"] for r in grp if isinstance(r.get("firstDispatchMs"), int)]
        if first:
            print(f"  Submission to first desktop dispatch (attempts only) · n={len(first)} · median {statistics.median(first):g}ms · p95 {pct(first,95)}ms")

report("All recorded builds", rows)
tagged = [r for r in rows if r.get("build")]
if tagged:
    newest = max(tagged, key=lambda r: int(r["build"]) if str(r["build"]).isdigit() else 0)["build"]
    cur_rows = [r for r in tagged if r.get("build") == newest]
    print("")
    report(f"Latest build (build {newest})", cur_rows)
PY
fi

echo ""
echo "=== 2. Offline Local Engine Micro-Benchmark (1,000 iterations) ==="
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cache="${TMPDIR:-/tmp}/blueski-cache"
cat > "$dir/Bench.swift" <<'SWIFT'
import Foundation
import CoreGraphics

@main struct Bench {
    static func measure(_ label:String, iterations:Int, _ body:() -> Void) {
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<iterations { body() }
        let totalMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
        let avgUs = (totalMs * 1000) / Double(iterations)
        print(String(format:"  %-36s %6.2f ms total  (%6.1f µs/op)", (label as NSString).utf8String!, totalMs, avgUs))
    }

    static func main() {
        measure("Tier-0 Command.plan (compound)", iterations:1000) {
            _ = Command.plan("Open Google Chrome and open Wikipedia in a new tab", currentHost:nil)
        }
        measure("Local navigation lead selection", iterations:1000) {
            _ = Command.navigationLead("Open example.org in Chrome and summarize the article",installed:{_ in false})
        }
        let tmp = URL(fileURLWithPath:NSTemporaryDirectory()).appendingPathComponent("blueski-bench-reflex.json")
        try? FileManager.default.removeItem(at:tmp)
        let engine = ReflexEngine(storagePath:tmp.path)
        engine.learn(intent:"open my messages in reddit", app:"Google Chrome", host:"www.reddit.com", steps:[ReflexStep(kind:"visit", value:"https://www.reddit.com/chat/")], verified:true)
        measure("ReflexEngine canonical match", iterations:1000) {
            _ = engine.match(intent:"please open my messages in reddit", app:"Google Chrome", host:"www.reddit.com")
        }
        try? FileManager.default.removeItem(at:tmp)

        let before = Observation(app:"Google Chrome", title:"Reddit", url:"https://www.reddit.com/", labels:["Home","Chat"])
        let after = Observation(app:"Google Chrome", title:"Reddit Chat", url:"https://www.reddit.com/chat/", labels:["Chats","New chat"])
        let summary = BatchExecutionSummary(requestedSteps:[Decision(action:"visit", argument:"https://www.reddit.com/chat/")], executedCount:1, skippedSteps:[], allSucceeded:true, changedScreen:true, openedApp:"Google Chrome")
        measure("TaskVerifier buildToolFeedback", iterations:1000) {
            _ = TaskVerifier.buildToolFeedback(summary:summary, executedSummary:"Visited reddit.com/chat", before:before, after:after, pixelChange:FrameChange(normX:0, normY:0, normW:1000, normH:1000, changedFraction:0.45))
        }

        func makeImg(_ spot:Bool) -> CGImage {
            let ctx = CGContext(data:nil, width:256, height:160, bitsPerComponent:8, bytesPerRow:0, space:CGColorSpaceCreateDeviceRGB(), bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(red:0.1, green:0.1, blue:0.1, alpha:1)
            ctx.fill(CGRect(x:0, y:0, width:256, height:160))
            if spot {
                ctx.setFillColor(red:1, green:1, blue:1, alpha:1)
                ctx.fill(CGRect(x:120, y:70, width:48, height:32))
            }
            return ctx.makeImage()!
        }
        let img1 = makeImg(false), img2 = makeImg(true)
        var fg = FrameGate()
        fg.prime(with:img1)
        measure("FrameGate 256x160 luma diff", iterations:200) {
            fg.prime(with:img1)
            _ = fg.feed(img2)
        }
        var filter = LiveFrameFilter()
        measure("LiveFrameFilter static skip", iterations:200) {
            _ = filter.shouldSend(img1)
        }
        let codexCfg = ModelConfig(backend:.codexCLI)
        measure("ModelRouter.route decision", iterations:1000) {
            _ = ModelRouter.route(request:"Click New Note", isDirectLocal:false, hasVerifiedReflex:false, isBrowser:false, hasControls:true, localBrainAvailable:true, provider:codexCfg)
        }
        let silence = Data(repeating:0, count:3200)
        measure("PCM16Codec.isVoiced (100ms)", iterations:1000) {
            _ = PCM16Codec.isVoiced(silence)
        }
        measure("WAVEncoder.encode (100ms)", iterations:1000) {
            _ = WAVEncoder.encode(pcm16:silence, sampleRate:16_000, channels:1)
        }
    }
}
SWIFT
SWIFT_FLAGS=(-O -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$cache")
SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null | cut -d. -f1 || echo 0)"
if [ "${SDK_MAJOR:-0}" -ge 27 ] 2>/dev/null; then
    SWIFT_FLAGS+=(-DBLUESKI_APPLE_VISION)
fi
swiftc "${SWIFT_FLAGS[@]}" \
    "$SRC/Commands.swift" "$SRC/Browser.swift" "$SRC/Desktop.swift" "$SRC/Session.swift" "$SRC/Keys.swift" "$SRC/Input.swift" \
    "$SRC/Voice.swift" "$SRC/SpeechIntent.swift" "$SRC/WindowWatch.swift" "$SRC/HandsFree.swift" "$SRC/Intelligence.swift" \
    "$SRC/FrameGate.swift" "$SRC/KeychainStore.swift" "$SRC/MacTools.swift" "$SRC/CameraCapture.swift" "$SRC/LiveTasks.swift" \
    "$SRC/GeminiLive.swift" "$SRC/RealtimeWebRTC.swift" "$SRC/RealtimeAudio.swift" "$SRC/LocalSTT.swift" "$SRC/SpeculativeEngine.swift" "$SRC/TaskVerifier.swift" \
    "$SRC/CompanionAndConfirm.swift" "$SRC/StreamPlanner.swift" "$SRC/LocalModels.swift" "$SRC/AppNotesAndRoutines.swift" "$SRC/OnboardingAndUpdater.swift" "$SRC/BlueskiLogo.swift" \
    "$SRC/Agent.swift" "$SRC/Planner.swift" "$SRC/SpeechOutput.swift" "$SRC/Providers.swift" "$SRC/HarnessBrains.swift" \
    "$SRC/CodexAppServer.swift" "$SRC/ReflexEngine.swift" "$SRC/Bridge.swift" "$SRC/LiveScreenFeed.swift" "$SRC/ScreenVideoEncoder.swift" "$SRC/MetalInkOverlay.swift" \
    "$SRC/FastActionDSL.swift" "$SRC/OpenAIResponsesSocket.swift" "$SRC/ContinuousLoopController.swift" "$SRC/SoundTriggers.swift" "$SRC/VoiceCues.swift" "$dir/Bench.swift" \
    -o "$dir/bench"
"$dir/bench"
