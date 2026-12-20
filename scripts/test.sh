#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SRC="$ROOT/app/Sources"
TESTS="$ROOT/tests"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cache="${TMPDIR:-/tmp}/blueski-cache"

COMMON_APP_FILES=(
    Commands.swift Browser.swift Desktop.swift CompanionAndConfirm.swift Session.swift
    Keys.swift Input.swift Voice.swift SpeechIntent.swift WindowWatch.swift HandsFree.swift
    Intelligence.swift FrameGate.swift KeychainStore.swift MacTools.swift CameraCapture.swift LiveTasks.swift
    GeminiLive.swift RealtimeWebRTC.swift RealtimeAudio.swift LocalSTT.swift SpeculativeEngine.swift TaskVerifier.swift
    StreamPlanner.swift LocalModels.swift AppNotesAndRoutines.swift OnboardingAndUpdater.swift
    BlueskiLogo.swift Agent.swift Planner.swift SpeechOutput.swift Providers.swift
    HarnessBrains.swift CodexAppServer.swift ReflexEngine.swift Bridge.swift
    LiveScreenFeed.swift ScreenVideoEncoder.swift MetalInkOverlay.swift FastActionDSL.swift OpenAIResponsesSocket.swift ContinuousLoopController.swift
    SoundTriggers.swift VoiceCues.swift
)

APP_FILES=()
for f in "${COMMON_APP_FILES[@]}"; do
    APP_FILES+=("$SRC/$f")
done

SWIFT_FLAGS=(-swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$cache")
SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null | cut -d. -f1 || echo 0)"
if [ "${SDK_MAJOR:-0}" -ge 27 ] 2>/dev/null; then
    SWIFT_FLAGS+=(-DBLUESKI_APPLE_VISION)
fi

echo "==> Running Commands tests"
swiftc "${SWIFT_FLAGS[@]}" "$SRC/Commands.swift" "$SRC/Browser.swift" "$SRC/Keys.swift" "$SRC/ReflexEngine.swift" "$SRC/Intelligence.swift" "$SRC/FrameGate.swift" "$SRC/KeychainStore.swift" "$SRC/MacTools.swift" "$TESTS/Tests.swift" -o "$dir/commands"
"$dir/commands"
echo "==> Running Input tests"
swiftc "${SWIFT_FLAGS[@]}" "$SRC/Desktop.swift" "$SRC/MetalInkOverlay.swift" "$SRC/Keys.swift" "$SRC/Input.swift" "$TESTS/InputTests.swift" -o "$dir/events"
"$dir/events"
if [[ "${1:-}" == "--ui" ]]; then
    echo "==> Running AppKit UI tests"
    swiftc "${SWIFT_FLAGS[@]}" "$SRC/Desktop.swift" "$SRC/Keys.swift" "$SRC/Input.swift" "$TESTS/AppKitTests.swift" -o "$dir/ui"
    "$dir/ui"
    echo "==> Running Browser typing tests"
    swiftc "${SWIFT_FLAGS[@]}" "$SRC/Desktop.swift" "$SRC/Keys.swift" "$SRC/Input.swift" "$SRC/Commands.swift" "$SRC/Browser.swift" "$SRC/ReflexEngine.swift" "$SRC/Intelligence.swift" "$SRC/FrameGate.swift" "$SRC/KeychainStore.swift" "$SRC/MacTools.swift" "$TESTS/BrowserTypingTests.swift" -o "$dir/browser"
    "$dir/browser"
fi
echo "==> Running Voice tests"
swiftc "${SWIFT_FLAGS[@]}" "${APP_FILES[@]}" "$TESTS/VoiceTests.swift" -o "$dir/voice"
"$dir/voice"
echo "==> Checking LiveNavigation compilation"
"$ROOT/scripts/navigation-test.sh" --compile-only
