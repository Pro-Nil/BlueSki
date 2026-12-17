#!/bin/bash
# Build distributable Blueski ZIP + DMG + SHA256SUMS + optional Apple Notarization & Ed25519 Update Manifest.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' app/Resources/Info.plist)"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' app/Resources/Info.plist)"
OUT_DIR="${BLUESKI_DIST_DIR:-$ROOT/dist}"
mkdir -p "$OUT_DIR"

if [ -n "${APPLE_NOTARY_PROFILE:-}" ] && [ -z "${BLUESKI_SIGN_IDENTITY:-}" ]; then
    echo "Notarization requires BLUESKI_SIGN_IDENTITY for Developer ID signing." >&2
    exit 1
fi
"$ROOT/scripts/build.sh"
APP="${BLUESKI_APP_OUT:-$ROOT/../Blueski.app}"

ZIP="$OUT_DIR/Blueski-${VER}-Mac.zip"
DMG="$OUT_DIR/Blueski-${VER}-Mac.dmg"
rm -f "$ZIP" "$DMG"

echo "==> Packaging ZIP: $ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
if [ -n "${APPLE_NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$ZIP" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl -a -t exec --verbose "$APP"
    rm -f "$ZIP"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
else
    echo "Local test packages only. Public distribution requires Developer ID signing and notarization." >&2
fi

echo "==> Packaging DMG: $DMG"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Blueski.app"
ln -s /Applications "$STAGE/Applications"
DMG_OK=0
for attempt in 1 2 3; do
    if hdiutil create -volname "Blueski $VER" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null; then
        DMG_OK=1
        break
    fi
    echo "hdiutil create attempt $attempt failed (retrying)..." >&2
    sleep 2
done
[ "$DMG_OK" = "1" ] || { echo "Error: hdiutil create failed after 3 attempts." >&2; exit 1; }

if [ -n "${BLUESKI_SIGN_IDENTITY:-}" ]; then
    codesign --force --timestamp --sign "$BLUESKI_SIGN_IDENTITY" "$DMG"
fi

if [ -n "${APPLE_NOTARY_PROFILE:-}" ]; then
    echo "==> Submitting DMG for Apple notarization (profile: $APPLE_NOTARY_PROFILE)"
    xcrun notarytool submit "$DMG" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    spctl -a -t open --context context:primary-signature --verbose "$DMG"
fi

(cd "$OUT_DIR" && shasum -a 256 "Blueski-${VER}-Mac.zip" "Blueski-${VER}-Mac.dmg" > SHA256SUMS.txt)
cat "$OUT_DIR/SHA256SUMS.txt"

if [ -n "${BLUESKI_UPDATE_PRIVKEY:-}" ] && [ -n "${BLUESKI_RELEASE_URL:-}" ]; then
    echo "==> Signing update manifest with Ed25519"
    swift "$ROOT/scripts/sign-manifest.swift" \
        --sign "$ZIP" \
        --version "$VER" \
        --build "$BUILD_NUM" \
        --url "$BLUESKI_RELEASE_URL" \
        --notes "Blueski $VER (build $BUILD_NUM)" \
        --out "$OUT_DIR/update-manifest.signed.json"
fi
