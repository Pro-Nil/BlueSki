#!/bin/bash
# Export a clean, zero-leak public repository copy ready for GitHub (excludes private Chat/, History/, Releases/, Research/, HANDOFF.md, engine/target/, dist/).
# Usage: ./scripts/prepare-public-repo.sh [output-dir]
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/../Blueski-Public}"

case "$OUT" in
    ""|"/"|"."|".."|"$HOME"|"$HOME/"|"$ROOT"|"$ROOT/")
        echo "Refusing unsafe output directory: '$OUT'" >&2
        exit 1
        ;;
esac

# Reserve a fresh directory atomically. Never clear a checkout, user files or a symlink.
if ! mkdir -- "$OUT"; then
    echo "Choose a new destination under an existing directory. Existing folders will not be replaced." >&2
    exit 1
fi
mkdir -p \
    "$OUT/Casks" \
    "$OUT/app/Sources" \
    "$OUT/app/Resources" \
    "$OUT/assets" \
    "$OUT/docs" \
    "$OUT/engine/src" \
    "$OUT/scripts" \
    "$OUT/tests" \
    "$OUT/.github/workflows" \
    "$OUT/.github/ISSUE_TEMPLATE"

cp "$ROOT/app/Sources/"*.swift "$OUT/app/Sources/"
for res in \
    Blueski.entitlements \
    Blueski.icns \
    Info.plist \
    mcp.example.json; do
    cp "$ROOT/app/Resources/$res" "$OUT/app/Resources/$res"
done

cp \
    "$ROOT/LICENSE" \
    "$ROOT/README.md" \
    "$ROOT/SECURITY.md" \
    "$ROOT/CHANGELOG.md" \
    "$ROOT/Makefile" \
    "$ROOT/.gitignore" \
    "$OUT/"

for doc in \
    BENCHMARKS.md \
    CODE_OF_CONDUCT.md \
    CONTRIBUTING.md \
    INTEGRATIONS.md; do
    cp "$ROOT/docs/$doc" "$OUT/docs/$doc"
done

cp "$ROOT/Casks/"*.rb "$OUT/Casks/"
cp "$ROOT/engine/Cargo.toml" "$ROOT/engine/Cargo.lock" "$ROOT/engine/deny.toml" "$OUT/engine/"
cp "$ROOT/engine/src/"*.rs "$OUT/engine/src/"
cp "$ROOT/tests/"*.swift "$OUT/tests/"

if [ -d "$ROOT/assets" ]; then
    for asset in "$ROOT/assets/"*; do
        [ -f "$asset" ] || continue
        case "$(basename "$asset")" in
            .DS_Store) continue ;;
        esac
        cp "$asset" "$OUT/assets/"
    done
fi

for tool in \
    bench.sh \
    bridge-test.sh \
    build-dmg.sh \
    build.sh \
    ci-check.sh \
    icon.swift \
    install.sh \
    local-identity.sh \
    model-test.sh \
    navigation-test.sh \
    prepare-public-repo.sh \
    setup-stt.sh \
    sign-manifest.swift \
    test.sh \
    verify_clients.py; do
    cp "$ROOT/scripts/$tool" "$OUT/scripts/$tool"
done

cp "$ROOT/.github/workflows/"*.yml "$OUT/.github/workflows/"
cp "$ROOT/.github/ISSUE_TEMPLATE/"*.yml "$OUT/.github/ISSUE_TEMPLATE/"
cp "$ROOT/.github/PULL_REQUEST_TEMPLATE.md" "$ROOT/.github/dependabot.yml" "$OUT/.github/"

chmod +x "$OUT/scripts/"*.sh "$OUT/scripts/sign-manifest.swift" 2>/dev/null || true

echo "==> Verifying clean public export at $OUT"
"$OUT/scripts/ci-check.sh"
du -sh "$OUT"
echo "Clean public repository ready at: $OUT"
