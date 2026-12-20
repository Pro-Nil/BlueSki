#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SRC="$ROOT/app/Sources"
TESTS="$ROOT/tests"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cache="${TMPDIR:-/tmp}/blueski-cache"
MCP_BIN="${BLUESKI_APP_OUT:-$ROOT/../Blueski.app}/Contents/MacOS/blueski-mcp"
if [ ! -x "$MCP_BIN" ]; then
    echo "Error: $MCP_BIN not found. Run ./scripts/build.sh first." >&2
    exit 1
fi
SWIFT_FLAGS=(-swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$cache")
SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null | cut -d. -f1 || echo 0)"
if [ "${SDK_MAJOR:-0}" -ge 27 ] 2>/dev/null; then
    SWIFT_FLAGS+=(-DBLUESKI_APPLE_VISION)
fi
swiftc "${SWIFT_FLAGS[@]}" \
    "$SRC/Commands.swift" "$SRC/Browser.swift" "$SRC/Desktop.swift" "$SRC/CompanionAndConfirm.swift" "$SRC/Session.swift" \
    "$SRC/Keys.swift" "$SRC/Input.swift" "$SRC/Voice.swift" "$SRC/SpeechIntent.swift" "$SRC/WindowWatch.swift" "$SRC/HandsFree.swift" \
    "$SRC/Intelligence.swift" "$SRC/FrameGate.swift" "$SRC/KeychainStore.swift" "$SRC/MacTools.swift" "$SRC/CameraCapture.swift" "$SRC/LiveTasks.swift" \
    "$SRC/GeminiLive.swift" "$SRC/RealtimeWebRTC.swift" "$SRC/RealtimeAudio.swift" "$SRC/LocalSTT.swift" "$SRC/SpeculativeEngine.swift" "$SRC/TaskVerifier.swift" \
    "$SRC/StreamPlanner.swift" "$SRC/LocalModels.swift" "$SRC/AppNotesAndRoutines.swift" "$SRC/OnboardingAndUpdater.swift" \
    "$SRC/BlueskiLogo.swift" "$SRC/Agent.swift" "$SRC/Planner.swift" "$SRC/SpeechOutput.swift" "$SRC/Providers.swift" \
    "$SRC/HarnessBrains.swift" "$SRC/CodexAppServer.swift" "$SRC/ReflexEngine.swift" "$SRC/Bridge.swift" \
    "$SRC/LiveScreenFeed.swift" "$SRC/ScreenVideoEncoder.swift" "$SRC/MetalInkOverlay.swift" "$SRC/FastActionDSL.swift" "$SRC/OpenAIResponsesSocket.swift" "$SRC/ContinuousLoopController.swift" "$SRC/SoundTriggers.swift" "$SRC/VoiceCues.swift" \
    "$TESTS/BridgeTests.swift" -o "$dir/test"
"$dir/test" "$MCP_BIN"
