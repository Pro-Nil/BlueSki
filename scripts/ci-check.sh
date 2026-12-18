#!/bin/bash
# Local & CI hygiene, leak, conflict-marker, and plist verification gate.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

FAIL=0
check_pattern() {
    local desc="$1"
    local pattern="$2"
    shift 2
    local hits
    hits="$(grep -rnE "$pattern" "$@" --exclude-dir=.git --exclude-dir=Releases --exclude-dir=History --exclude-dir=Chat --exclude-dir=Research --exclude-dir=target --exclude-dir=dist --exclude=HANDOFF.md --exclude=ci-check.sh --exclude=prepare-public-repo.sh 2>/dev/null || true)"
    if [ -n "$hits" ]; then
        echo "FAIL [$desc]:"
        echo "$hits"
        FAIL=1
    else
        echo "PASS [$desc]"
    fi
}

echo "==> Blueski CI Hygiene & Leak Gate"
TARGETS=(Casks README.md CHANGELOG.md SECURITY.md Makefile docs app/Sources app/Resources engine/Cargo.toml engine/deny.toml engine/src tests scripts .github)
check_pattern "No hardcoded personal /Users/<user> paths" '/Users/[a-zA-Z0-9._-]+/' "${TARGETS[@]}"
check_pattern "No git merge conflict markers" '^(<<<<<<<|=======|>>>>>>>)' "${TARGETS[@]}"
check_pattern "No leaked API keys or private keys" '(sk-proj-|sk-ant-|AIza[0-9A-Za-z_-]{30,}|ghp_[0-9A-Za-z]{30,}|BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY)' "${TARGETS[@]}"

plutil -lint app/Resources/Info.plist >/dev/null
echo "PASS [Info.plist valid]"
plutil -lint app/Resources/Blueski.entitlements >/dev/null
echo "PASS [Blueski.entitlements valid]"

for cask in Casks/*.rb; do
    [ -f "$cask" ] || continue
    ruby -c "$cask" >/dev/null
    echo "PASS [$cask Ruby syntax valid]"
done

if [ "$FAIL" -ne 0 ]; then
    echo "CI hygiene check FAILED." >&2
    exit 1
fi
echo "CI hygiene check PASSED."
