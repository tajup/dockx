#!/bin/zsh
# Creates a local, self-signed code-signing identity in its own keychain.
# Why: macOS ties Accessibility / Screen Recording permissions to an app's signature. Ad-hoc signing
# changes the signature on every build, so you would have to re-grant permissions after each rebuild.
# A stable identity keeps the grants. Nothing here touches your login keychain.
set -e
NAME="${1:-DockX Local Signing}"
KC="$HOME/Library/Keychains/dockx-signing.keychain-db"
PWFILE="$HOME/.dockx-signing-pw"

if [ -f "$KC" ] && security find-identity -p codesigning "$KC" 2>/dev/null | grep -q "$NAME"; then
  echo "Identity '$NAME' already exists:"; security find-identity -p codesigning "$KC" | grep "$NAME"; exit 0
fi

[ -f "$PWFILE" ] || (umask 077; openssl rand -hex 16 > "$PWFILE")
PW=$(cat "$PWFILE")
rm -f "$KC"
security create-keychain -p "$PW" "$KC"
security set-keychain-settings "$KC"            # never auto-lock
security unlock-keychain -p "$PW" "$KC"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
P12PW=$(openssl rand -hex 8)
cat > "$TMP/c.cnf" <<CNF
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
CNF
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/k.pem" -out "$TMP/c.pem" -days 3650 -config "$TMP/c.cnf" 2>/dev/null
openssl pkcs12 -export -inkey "$TMP/k.pem" -in "$TMP/c.pem" -out "$TMP/id.p12" -passout "pass:$P12PW" -legacy 2>/dev/null \
  || openssl pkcs12 -export -inkey "$TMP/k.pem" -in "$TMP/c.pem" -out "$TMP/id.p12" -passout "pass:$P12PW"
security import "$TMP/id.p12" -k "$KC" -P "$P12PW" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PW" "$KC" >/dev/null 2>&1
# Add the keychain to the user search list (keeps your existing keychains).
EXISTING=$(security list-keychains -d user | tr -d '"' | tr '\n' ' ')
security list-keychains -d user -s "$KC" $EXISTING

echo "Created identity:"
security find-identity -p codesigning "$KC" | grep "$NAME"
echo "Pass the hash above to scripts/build.sh --identity <hash>"
