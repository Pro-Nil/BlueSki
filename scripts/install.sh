#!/bin/bash
# One-command macOS source installer for Blueski (Swift + Rust, zero Python/Electron required).
# Usage: ./scripts/install.sh [--install-applications] [--open]
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

INSTALL_APPS=0
OPEN_APP=0
for arg in "$@"; do
    case "$arg" in
        --install-applications) INSTALL_APPS=1 ;;
        --open) OPEN_APP=1 ;;
        -h|--help)
            echo "Usage: ./scripts/install.sh [--install-applications] [--open]"
            exit 0
            ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

[ "$(uname -s)" = "Darwin" ] || { echo "Blueski runs on macOS 14+." >&2; exit 1; }
MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
[ "$MAJOR" -ge 14 ] || { echo "macOS 14 or newer is required (found $(sw_vers -productVersion))." >&2; exit 1; }
command -v swiftc >/dev/null 2>&1 || { echo "Swift Command Line Tools missing. Run: xcode-select --install" >&2; exit 1; }

if [ "$INSTALL_APPS" = "1" ]; then
    TARGET="/Applications/Blueski.app"
    STAGE=$(mktemp -d /Applications/.blueski-install.XXXXXX)
    trap 'rm -rf "$STAGE"' EXIT
    export BLUESKI_APP_OUT="$STAGE/Blueski.app"
fi

echo "==> Building Blueski.app (Swift + Rust)"
./scripts/build.sh
BUILT="${BLUESKI_APP_OUT:-$ROOT/../Blueski.app}"

if [ "$INSTALL_APPS" = "1" ]; then
    codesign --verify --deep --strict "$BUILT"
    if [ -L "$TARGET" ] || pgrep -x Blueski >/dev/null 2>&1; then
        echo "Quit Blueski and check that the install path is not a symlink. No changes made." >&2
        exit 1
    fi
    BACKUP=""
    if [ -e "$TARGET" ]; then
        ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$TARGET/Contents/Info.plist")
        [ "$ID" = "local.blueski.desktop" ] || { echo "Unexpected existing app. Stopping." >&2; exit 1; }
        BACKUP=$(mktemp -d /Applications/Blueski-Rollback.XXXXXX)/Blueski.app
        echo "==> Keeping previous version at $BACKUP"
        mv "$TARGET" "$BACKUP"
    fi
    if ! mv "$BUILT" "$TARGET"; then
        if [ -n "$BACKUP" ] && [ ! -e "$TARGET" ]; then mv "$BACKUP" "$TARGET"; fi
        exit 1
    fi
else
    TARGET="$BUILT"
fi

echo "==> Running local setup check (--doctor)"
"$TARGET/Contents/MacOS/Blueski" --doctor || true

if [ "$OPEN_APP" = "1" ]; then
    open "$TARGET"
fi
echo "==> Done: $TARGET"
