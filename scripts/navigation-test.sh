#!/bin/bash
# This opt-in test opens one real Wikipedia tab in Google Chrome.
# Pass --compile-only to verify compilation without opening Chrome.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SRC="$ROOT/app/Sources"
TESTS="$ROOT/tests"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cache="${TMPDIR:-/tmp}/blueski-cache"
SWIFT_FLAGS=(-O -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$cache")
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
    "$TESTS/LiveNavigation.swift" -o "$dir/test"
if [[ "${1:-}" == "--compile-only" ]]; then
    echo "LiveNavigation compiled cleanly."
    exit 0
fi
"$dir/test"
