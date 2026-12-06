#!/bin/zsh
# Creates a stable self-signed code-signing identity for ContainerBar.
#
# Why: macOS TCC grants (e.g. "access files on a removable volume", which the
# container CLI needs when the container data root lives on an external drive)
# are NOT persisted for ad-hoc signed apps — the prompt repeats forever. A
# stable signing identity makes the grant survive relaunches and rebuilds.
#
# Usage:  ./Scripts/make_signing_identity.sh [certificate-name]
set -euo pipefail

CERT_NAME="${1:-ContainerBar Self-Signed}"

if security find-identity -v -p codesigning | grep -q "$CERT_NAME"; then
    echo "==> identity '$CERT_NAME' already exists"
    exit 0
fi

echo "==> generating self-signed code-signing identity '$CERT_NAME'"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS="$(openssl rand -hex 16)"

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 -nodes \
    -subj "/CN=${CERT_NAME}" \
    -addext "extendedKeyUsage=codeSigning" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null

openssl pkcs12 -export -legacy \
    -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -name "$CERT_NAME" \
    -out "$TMP/identity.p12" -password pass:"$PASS"

# -T pre-approves codesign so key use doesn't prompt on every build.
security import "$TMP/identity.p12" \
    -k "$HOME/Library/Keychains/login.keychain-db" \
    -P "$PASS" -T /usr/bin/codesign

security find-identity -v -p codesigning | grep "$CERT_NAME" \
    || { echo "==> identity created but not yet visible to codesign; try: security list-keychains" >&2; exit 1; }

echo "==> done. 'build.sh' will now use '$CERT_NAME' automatically."
echo "==> Note: after the next (re)install, click 'Allow' once in the"
echo "    removable-volume prompt; it should not appear again."
