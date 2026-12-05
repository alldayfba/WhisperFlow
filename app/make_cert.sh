#!/bin/bash
# Create the STABLE self-signed "WhisperShell Dev" code-signing identity — ONCE.
# TCC grants (Mic / Accessibility / Input Monitoring) key to this identity, so it must
# never be regenerated after first grant, or all permissions reset. Idempotent: if the
# identity already exists it does nothing.
#
# Needs OpenSSL 3.x (Homebrew) — macOS LibreSSL can't produce an Apple-importable p12.
set -euo pipefail

CN="WhisperShell Dev"
LOGIN_KC="$HOME/Library/Keychains/login.keychain-db"
KEEP_DIR="$HOME/Library/Application Support/WhisperFlow/cert"   # archive of cert.pem (NOT the key)

if security find-certificate -c "$CN" "$LOGIN_KC" >/dev/null 2>&1; then
  echo "[cert] '$CN' already in login keychain — reusing (do NOT regenerate)."
  exit 0
fi

SSL="/opt/homebrew/opt/openssl@3/bin/openssl"
[ -x "$SSL" ] || SSL="/usr/local/opt/openssl@3/bin/openssl"   # Intel Homebrew
if [ ! -x "$SSL" ]; then
  echo "[cert] FATAL: OpenSSL 3.x not found at $SSL. Install with: brew install openssl@3" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PW="$("$SSL" rand -hex 16)"   # throwaway: only protects the temp .p12 for the import below

"$SSL" req -x509 -newkey rsa:2048 -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -days 3650 -nodes \
  -subj "/CN=$CN" \
  -addext "basicConstraints=critical,CA:false" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" >/dev/null 2>&1

"$SSL" pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -out "$TMP/ws.p12" -passout pass:$PW -name "$CN" >/dev/null 2>&1

security import "$TMP/ws.p12" -k "$LOGIN_KC" -P "$PW" -T /usr/bin/codesign   # only codesign may use the key

mkdir -p "$KEEP_DIR"
cp "$TMP/cert.pem" "$KEEP_DIR/WhisperShell-Dev.cert.pem"

echo "[cert] Created + imported '$CN'. Archived public cert to $KEEP_DIR."
echo "[cert] Verify: codesign can sign by name (it will not appear in 'find-identity -v -p codesigning' because it is untrusted — that is expected and fine for local TCC)."
