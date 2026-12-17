#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SRC="$ROOT/app/Sources"
TESTS="$ROOT/tests"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
SWIFT_FLAGS=(-swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "${TMPDIR:-/tmp}/blueski-cache")
SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null | cut -d. -f1 || echo 0)"
if [ "${SDK_MAJOR:-0}" -ge 27 ] 2>/dev/null; then
    SWIFT_FLAGS+=(-DBLUESKI_APPLE_VISION)
fi
swiftc "${SWIFT_FLAGS[@]}" \
    "$SRC/RealtimeAudio.swift" "$SRC/Voice.swift" "$SRC/SpeechIntent.swift" "$SRC/Commands.swift" "$SRC/Browser.swift" "$SRC/Keys.swift" "$SRC/ReflexEngine.swift" \
    "$SRC/FrameGate.swift" "$SRC/KeychainStore.swift" "$SRC/TaskVerifier.swift" "$SRC/LocalModels.swift" "$SRC/AppNotesAndRoutines.swift" \
    "$SRC/Planner.swift" "$SRC/Providers.swift" "$SRC/HarnessBrains.swift" "$SRC/CodexAppServer.swift" "$SRC/Intelligence.swift" \
    "$TESTS/ModelTests.swift" -o "$dir/model"
"$dir/model"
