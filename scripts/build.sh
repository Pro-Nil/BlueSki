#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SRC="$ROOT/app/Sources"
RES="$ROOT/app/Resources"
SCRIPTS="$ROOT/scripts"

if ! command -v cargo >/dev/null 2>&1; then
    for candidate in "${BLUESKI_CARGO_BIN:-}" "${CARGO_HOME:-}/bin" "$HOME/.cargo/bin"; do
        if [ -n "$candidate" ] && [ -x "$candidate/cargo" ]; then
            export PATH="$candidate:$PATH"
            break
        fi
    done
fi

if ! command -v cargo >/dev/null 2>&1; then
    echo "Error: cargo not found on PATH. Install Rust via https://rustup.rs or set CARGO_HOME." >&2
    exit 1
fi

APP="${BLUESKI_APP_OUT:-$ROOT/../Blueski.app}"
ENTS="$RES/Blueski.entitlements"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
cp "$RES/Blueski.icns" "$APP/Contents/Resources/"

SIGN_ID="${BLUESKI_SIGN_IDENTITY:-}"
SIGN_KC=""
TIMESTAMP_FLAG="--timestamp"
if [ -z "$SIGN_ID" ] && [ "${BLUESKI_ADHOC:-0}" != "1" ] && [ -x "$SCRIPTS/local-identity.sh" ]; then
    if SIGN_ID="$("$SCRIPTS/local-identity.sh")" && [ -n "$SIGN_ID" ]; then
        SIGN_KC="$HOME/Library/Keychains/blueski-signing.keychain-db"
        TIMESTAMP_FLAG="--timestamp=none"
    else
        echo "Local signing failed. Refusing to silently change the app identity." >&2
        exit 1
    fi
elif [ -z "$SIGN_ID" ]; then
    SIGN_ID="-"
    TIMESTAMP_FLAG="--timestamp=none"
fi

sign_bin() {
    local target="$1"
    local with_ents="${2:-0}"
    local args=(--force --options runtime "$TIMESTAMP_FLAG")
    if [ "$with_ents" = "1" ] && [ -f "$ENTS" ]; then
        args+=(--entitlements "$ENTS")
    fi
    if [ -n "$SIGN_KC" ] && [ -f "$SIGN_KC" ]; then
        args+=(--keychain "$SIGN_KC")
    fi
    codesign "${args[@]}" --sign "$SIGN_ID" "$target"
}

cargo build --release --locked --manifest-path engine/Cargo.toml
cp "${CARGO_TARGET_DIR:-engine/target}/release/blueski-mcp" "$APP/Contents/MacOS/blueski-mcp"
sign_bin "$APP/Contents/MacOS/blueski-mcp" 0

cp "$RES/Info.plist" "$APP/Contents/"
if [ -n "${BLUESKI_UPDATE_PUBLIC_KEY:-}" ]; then
    if ! printf '%s' "$BLUESKI_UPDATE_PUBLIC_KEY" | grep -Eq '^[A-Za-z0-9+/=]{40,64}$'; then
        echo "Error: BLUESKI_UPDATE_PUBLIC_KEY must be a valid Base64 Curve25519 public key." >&2
        exit 1
    fi
    /usr/libexec/PlistBuddy -c "Delete :BlueskiUpdatePublicKey" "$APP/Contents/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :BlueskiUpdatePublicKey string $BLUESKI_UPDATE_PUBLIC_KEY" "$APP/Contents/Info.plist"
fi

SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null | cut -d. -f1 || echo 0)"
SWIFT_FLAGS=(-O -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "${TMPDIR:-/tmp}/blueski-cache")
if [ "${SDK_MAJOR:-0}" -ge 27 ] 2>/dev/null; then
    SWIFT_FLAGS+=(-DBLUESKI_APPLE_VISION)
fi

swiftc "${SWIFT_FLAGS[@]}" "$SRC"/*.swift -o "$APP/Contents/MacOS/Blueski"
sign_bin "$APP" 1
codesign --verify --deep --strict "$APP"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
echo "Built $APP (signed: $SIGN_ID)"
