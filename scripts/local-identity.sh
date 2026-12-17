#!/bin/bash
# Print the SHA-1 of a stable, self-signed code signing identity for local
# Blueski builds, creating it once in an isolated keychain (never touches login keychain).
# Permissions (Accessibility, Screen Recording, Mic, Camera) survive all future rebuilds.
# Remove anytime with:
#   security delete-keychain ~/Library/Keychains/blueski-signing.keychain-db
#   rm -f "$HOME/Library/Application Support/Blueski/signing-keychain.pass"
set -eu

NAME="Blueski Local Signing"
KC="$HOME/Library/Keychains/blueski-signing.keychain-db"
SUPPORT="$HOME/Library/Application Support/Blueski"
PASSFILE="$SUPPORT/signing-keychain.pass"

identity() {
  security find-certificate -c "$NAME" -Z "$KC" 2>/dev/null | awk '/SHA-1/{print $3; exit}'
}

if [ -f "$KC" ] && [ -f "$PASSFILE" ]; then
  security unlock-keychain -p "$(cat "$PASSFILE")" "$KC" >/dev/null 2>&1 || true
  id="$(identity)"
  if [ -n "$id" ]; then
    echo "$id"
    exit 0
  fi
fi

if [ -e "$KC" ] || [ -e "$PASSFILE" ]; then
  echo "Local signing identity is incomplete or unreadable. Restore it or use BLUESKI_ADHOC=1 for an isolated test." >&2
  exit 1
fi

command -v openssl >/dev/null 2>&1 || { echo "openssl required for local signing" >&2; exit 1; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/cs.cnf" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$WORK/cs.cnf" \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null

P12PASS="$(openssl rand -hex 16)"
export P12PASS
openssl pkcs12 -export -legacy -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$NAME" \
    -out "$WORK/id.p12" -passout env:P12PASS 2>/dev/null \
  || openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$NAME" \
    -out "$WORK/id.p12" -passout env:P12PASS

mkdir -p "$SUPPORT"
chmod 700 "$SUPPORT"
( umask 077; openssl rand -hex 24 > "$PASSFILE" )
KCPASS="$(cat "$PASSFILE")"

security create-keychain -p "$KCPASS" "$KC"
security set-keychain-settings -t 300 -l "$KC"
security unlock-keychain -p "$KCPASS" "$KC"
security import "$WORK/id.p12" -k "$KC" -P "$P12PASS" -T /usr/bin/codesign >/dev/null
unset P12PASS
security set-key-partition-list -S apple-tool:,apple: -s -k "$KCPASS" "$KC" >/dev/null

# Add isolated keychain to user search list without displacing login keychain (handles spaces in paths).
KEYCHAINS=()
while IFS= read -r line; do
    path="$(printf '%s' "$line" | sed -E 's/^[[:space:]]*"?//; s/"?[[:space:]]*$//')"
    [ -n "$path" ] && [ "$path" != "$KC" ] && KEYCHAINS+=("$path")
done < <(security list-keychains -d user)
KEYCHAINS+=("$KC")
security list-keychains -d user -s "${KEYCHAINS[@]}" >/dev/null 2>&1 || true

identity
