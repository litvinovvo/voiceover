#!/bin/zsh
# Creates (once) a self-signed code-signing identity in a dedicated keychain and prints its name.
# The private key never leaves $VOICEOVER_SIGNING_DIR (default ~/.config/voiceover-signing); keep it backed up
# so updates keep the same signature (macOS keeps login items and permissions across versions).
set -euo pipefail

NAME="Voiceover Self-Signed"
DIR="${VOICEOVER_SIGNING_DIR:-$HOME/.config/voiceover-signing}"
KEYCHAIN="$DIR/signing.keychain-db"
PASSFILE="$DIR/keychain-password"

if [[ ! -f "$KEYCHAIN" ]]; then
  mkdir -p "$DIR" && chmod 700 "$DIR"
  umask 077
  openssl rand -hex 24 > "$PASSFILE"
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
  openssl req -x509 -newkey rsa:3072 -sha256 -days 3650 -nodes -config "$TMP/cert.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
  P12PASS="$(openssl rand -hex 16)"
  openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
    -out "$TMP/id.p12" -passout "pass:$P12PASS" 2>/dev/null \
    || openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
      -out "$TMP/id.p12" -passout "pass:$P12PASS"
  security create-keychain -p "$(cat "$PASSFILE")" "$KEYCHAIN"
  security set-keychain-settings "$KEYCHAIN"
  security import "$TMP/id.p12" -k "$KEYCHAIN" -P "$P12PASS" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$(cat "$PASSFILE")" "$KEYCHAIN" >/dev/null
  cp "$TMP/cert.pem" "$DIR/certificate.pem"
  echo "created signing identity '$NAME' in $KEYCHAIN" >&2
fi

security unlock-keychain -p "$(cat "$PASSFILE")" "$KEYCHAIN"
if ! security list-keychains -d user | grep -q "$KEYCHAIN"; then
  security list-keychains -d user -s "$KEYCHAIN" $(security list-keychains -d user | tr -d '"')
fi
echo "$NAME"
