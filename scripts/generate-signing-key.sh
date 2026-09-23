#!/usr/bin/env bash
# Generate the CLAY package signing keypair.
# Stores private key in keys/ (gitignored), public key in keys/pubring.gpg
# for verification. Run once; the key is long-lived.
set -eu
export LC_ALL=C

project_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
keys_dir="$project_root/keys"
mkdir -p "$keys_dir"

# Only generate if no key exists yet
if [[ -f "$keys_dir/secring.gpg" && -f "$keys_dir/pubring.gpg" ]]; then
    echo "Signing keypair already exists in $keys_dir"
    gpg --homedir "$keys_dir" --list-secret-keys --keyid-format LONG
    exit 0
fi

# Generate a dedicated key for CLAY package signing
cat > "$keys_dir/batch" <<BATCH
%echo Generating CLAY package signing key
Key-Type: RSA
Key-Length: 4096
Subkey-Type: RSA
Subkey-Length: 4096
Name-Real: CLAY Package Signing
Name-Comment: clay-linux distribution package signing key
Name-Email: clay@local
Expire-Date: 0
%no-protection
%commit
%echo Key generated
BATCH

gpg --homedir "$keys_dir" --batch --generate-key "$keys_dir/batch"
rm -f "$keys_dir/batch"

# Export public key for distribution
gpg --homedir "$keys_dir" --export --armor > "$keys_dir/clay-pkg-signing-key.asc"

echo "Generated keypair in $keys_dir"
gpg --homedir "$keys_dir" --list-secret-keys --keyid-format LONG
echo "Public key exported to $keys_dir/clay-pkg-signing-key.asc"
