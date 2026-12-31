#!/bin/bash
# Creates the self-signed code signing identity "openDMS Local Signing" in the
# login keychain. Does nothing if the identity already exists.
#
# macOS lists the certificate as not trusted; codesign works with it anyway.
# The private key exists outside the keychain only in a temporary folder that
# is removed when the script ends. It is never exported or printed.
set -euo pipefail
umask 077

name="openDMS Local Signing"
keychain=$(security login-keychain | sed -e 's/^[[:space:]]*"//' -e 's/"$//')

identities=$(security find-identity -p codesigning "$keychain")
if [[ $identities == *"\"$name\""* ]]; then
    echo "The identity \"$name\" already exists. Nothing to do."
    exit 0
fi

folder=""
cleanup() {
    # Only the files this script created, never a whole tree.
    if [[ -n $folder ]]; then
        rm -f "$folder/openssl.cnf" "$folder/key.pem" "$folder/certificate.pem"
        rmdir "$folder"
    fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
folder=$(mktemp -d "${TMPDIR:-/tmp}/opendms-signing.XXXXXX")

cat > "$folder/openssl.cnf" <<CONFIG
[req]
distinguished_name = subject
x509_extensions = extensions
prompt = no
[subject]
CN = $name
[extensions]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONFIG

# The system's LibreSSL writes a key format that "security import" reads.
/usr/bin/openssl genrsa -out "$folder/key.pem" 2048 2>/dev/null
/usr/bin/openssl req -new -x509 -days 3650 -config "$folder/openssl.cnf" \
    -key "$folder/key.pem" -out "$folder/certificate.pem"

# Key and certificate are imported separately, so no export password is needed.
security import "$folder/key.pem" -k "$keychain" -t priv -f openssl -T /usr/bin/codesign
security import "$folder/certificate.pem" -k "$keychain" -t cert

echo "Created the identity \"$name\" in the login keychain."
