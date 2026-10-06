#!/usr/bin/env bash
# Generate the CLAY package signing key, and the trusted public key that CLAY itself
# carries.
#
# WHAT CHANGED, and why.
#
# The previous key was an RSA-4096 OpenPGP key and packages were signed with
# `gpg --detach-sign --armor`. That had two consequences, and the second is the one that
# mattered:
#
#   1. The signature format is OpenPGP. Verifying it needs gpg, or sqv, or gpgv.
#      Measured on the installed root: none of the three is present. So the signature
#      could not be verified in the only place verification has to happen, at install time.
#   2. The signature never reached the installation medium anyway. The medium carried 144
#      packages and 0 .sig files, so the installer was not given anything to verify even if
#      it could.
#
# The key is now Ed25519 and the signature is a raw detached signature that `openssl
# pkeyutl -verify` checks. openssl IS in the package set (openssl-3.5.7-x86_64.clay owns
# /usr/bin/openssl), so this introduces NO new runtime dependency and no new package --
# which is the constraint that made GPG unusable in the first place.
#
# Ed25519 rather than RSA: verification is then one call with no digest selection and no
# padding mode, so there is no configuration that can produce a verifier which silently
# accepts the wrong thing.
#
# TRUST MODEL. The private key never leaves this directory and is gitignored. The public
# key is installed to /usr/lib/clay/trusted-keys/ on the CLAY system -- from the CLAY
# system, never from a medium. A key delivered next to the packages it signs proves
# nothing: anyone who can replace a package can replace the key that vouches for it.
#
# This is a DEVELOPMENT key. It is generated on one machine and, for now, copied. Before a
# real release the key must live in the release owner's HSM or offline host, the public key
# must be published, and rotation needs a policy -- who signs the next key, and how a
# revocation reaches an already-installed system. None of that is invented here; see
# docs/security-remediation-design.md 9.
#
# Usage:
#   scripts/generate-signing-key.sh              generate if absent
#   scripts/generate-signing-key.sh --force      generate a NEW key, keeping the old .pub
set -eu
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
keys_dir="$project_root/keys"
priv="$keys_dir/clay-release-ed25519.pem"
pub="$keys_dir/clay-release-ed25519.pub"
trust="$project_root/rootfs/usr/lib/clay/trusted-keys"
force=0
[[ "${1:-}" == "--force" ]] && force=1

command -v openssl >/dev/null 2>&1 || {
    echo "FAIL: openssl not found; it is required to generate and verify package signatures" >&2
    exit 1
}

mkdir -p "$keys_dir"

if [[ -f "$priv" && -f "$pub" && "$force" -eq 0 ]]; then
    echo "CLAY package signing key already exists: $priv"
else
    [[ "$force" -eq 0 || ! -f "$pub" ]] || cp -p "$pub" "$pub.superseded.$(date -u +%Y%m%d%H%M%S)"
    echo "Generating a new CLAY package signing key (Ed25519)"
    # No passphrase. The private key is a build artifact under the same control as the
    # packages it signs; a passphrase would protect it from the threat model that matters
    # here and against the one that does not. If the key moves to an offline release host,
    # that decision is revisited there and documented.
    openssl genpkey -algorithm ed25519 -out "$priv" 2>/dev/null
    chmod 600 "$priv"
    openssl pkey -in "$priv" -pubout -out "$pub" 2>/dev/null
    chmod 644 "$pub"
    echo "  private: $priv (mode 600, gitignored)"
    echo "  public:  $pub"
fi

# The key identifier: the first 16 hex of the sha256 of the DER public key. It is
# printed in every verification line so an operator can tell WHICH key signed something
# without opening the keyring. Not a security property -- a hostile signer chooses their own
# -- it is a diagnostic one.
keyid=$(openssl pkey -pubin -in "$pub" -outform DER 2>/dev/null | sha256sum | cut -c1-16)
echo "  key id:  $keyid"

# Deploy into CLAY's own trusted keyring. This directory is part of the rootfs site policy,
# so the public key travels with the distribution rather than with any particular medium.
mkdir -p "$trust"
cp -p "$pub" "$trust/$(basename "$pub")"
chmod 644 "$trust/$(basename "$pub")"
echo "  trusted: $trust/$(basename "$pub")"

# Prove the pair works, here, now -- before anything depends on it. A keypair that does not
# verify is discovered by the first tampered-package test rather than here, which wastes a
# whole test cycle to learn something checkable in milliseconds.
printf 'clay-package-v1 selftest' > /tmp/.clay-keytest.$$
openssl pkeyutl -sign -inkey "$priv" -rawin -in /tmp/.clay-keytest.$$ -out /tmp/.clay-keytest.$$.sig 2>/dev/null
if openssl pkeyutl -verify -pubin -inkey "$pub" -rawin -in /tmp/.clay-keytest.$$ \
        -sigfile /tmp/.clay-keytest.$$.sig >/dev/null 2>&1; then
    echo "  selftest: sign+verify OK"
else
    echo "FAIL: the generated keypair does not verify against itself" >&2
    rm -f /tmp/.clay-keytest.$$
    exit 1
fi
# And the negative direction, because a verifier never seen rejecting is not a verifier.
printf 'clay-package-v1 TAMPERED' > /tmp/.clay-keytest.$$
if openssl pkeyutl -verify -pubin -inkey "$pub" -rawin -in /tmp/.clay-keytest.$$ \
        -sigfile /tmp/.clay-keytest.$$.sig >/dev/null 2>&1; then
    echo "FAIL: the keypair VERIFIED a tampered message -- it is not doing anything" >&2
    rm -f /tmp/.clay-keytest.$$ /tmp/.clay-keytest.$$.sig
    exit 1
fi
echo "  selftest: tampered message correctly REJECTED"
rm -f /tmp/.clay-keytest.$$ /tmp/.clay-keytest.$$.sig

echo
echo "Package signature format:"
echo "  signed message : 'clay-package-v1 <sha256 of the .clay file>'  (no trailing newline)"
echo "  signature file : <pkg>.clay.sig, raw Ed25519, made by openssl pkeyutl -sign -rawin"
echo "  verification   : openssl pkeyutl -verify -pubin -inkey <trusted>.pub -rawin"