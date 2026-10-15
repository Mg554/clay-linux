#!/usr/bin/env bash
# Test the package signature gate. Seven negative controls and one positive, all required.
#
# THE CONTRACT, and it is the installer's contract, not the signer's:
#
#   no file from a package enters the target filesystem unless that package is VERIFIED.
#   Every other state is a hard stop with the reason named.
#
# WHAT IS UNDER TEST. `verify_package()` is extracted from rootfs/usr/sbin/clay-install with
# sed and run against fixture packages, rather than copied into this file. A copy is free to
# drift from the thing it validates, and drift is how a marker ends up asserting behaviour
# the product does not have -- the failure mode docs/testing-principles.md 1 calls out, and
# one this project has already paid for. If the extraction fails or comes back suspiciously
# short, this script aborts rather than testing a stub. Section 8.3 of those principles: a
# test that cannot fail loudly should be fixed before its result is believed.
#
# Why not a full install per case: the original evidence for this defect was a tampered
# package installed end to end, which is one QEMU cycle per case. Seven controls in that
# shape is not a test suite, it is an afternoon. The installer's own gate function is what is
# being tested, so it is driven directly, and the end-to-end tamper install is a separate
# script (verify-tamper-install.sh).
#
# Reference: docs/testing-principles.md 1 (assert the contract), 3.2 (demonstrate the
# failure), 4 (missing evidence is UNKNOWN).
set -u
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
installer="$project_root/rootfs/usr/sbin/clay-install"
priv="$project_root/keys/clay-release-ed25519.pem"
pub="$project_root/keys/clay-release-ed25519.pub"
priv2="$project_root/keys/clay-untrusted-test-ed25519.pem"   # generated here, never trusted

pass=0; fail=0
ok()  { printf 'PASS  %-52s %s\n' "$1" "${2:-}"; pass=$((pass+1)); }
bad() { printf 'FAIL  %-52s %s\n' "$1" "${2:-}"; fail=$((fail+1)); }

[ -f "$installer" ] || { echo "FAIL: no installer at $installer" >&2; exit 1; }
[ -f "$priv" ] || { echo "FAIL: no signing key at $priv (run scripts/generate-signing-key.sh)" >&2; exit 1; }
[ -f "$pub" ]  || { echo "FAIL: no public key at $pub" >&2; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/clay-sigtest.XXXXXX")
trap 'rm -rf "$work"' EXIT

# --- the extraction, and a loud abort if it did not work -------------------------------
# verify_package() plus sig_message_for() must come out of the installer intact. A silent
# partial extraction would produce VERIFY_RESULT from a stub that always succeeds, and every
# negative control below would then "pass" for the wrong reason.
sed -n '/^sig_message_for()/,/^}/p;/^verify_package()/,/^}/p' "$installer" > "$work/fns.sh"
nlines=$(wc -l < "$work/fns.sh")
nbraces=$(grep -c '^}' "$work/fns.sh")
say() { printf '%s\n' "$*"; }
say "== extraction from the installer =="
say "  extracted $nlines line(s), $nbraces function(s) from rootfs/usr/sbin/clay-install"

# On CONTENT, not on a line count. A minimum line count is a proxy that has to be kept in
# step with the function by hand, and the first version of this file set it at 60 against a
# real 55-line extraction -- so it aborted on a correct extraction and would have needed
# raising every time the function grew. The markers below are the actual invariants: each
# one is a distinct behaviour, so each missing means something real is gone.
say "  checking the extraction carries every branch"
for token in VERIFY_RESULT VERIFY_WHY trust_dir openssl 'pkeyutl' sha256sum \
              'VERIFY_RESULT=VERIFIED' 'VERIFY_RESULT=UNKNOWN' 'VERIFY_RESULT=REJECTED'; do
    if grep -q -- "$token" "$work/fns.sh"; then
        ok "extracted body contains $token" ""
    else
        bad "extracted body contains $token" "absent -- refusing to test a stub"
        echo "FAIL: the extraction is incomplete. See above." >&2
        exit 1
    fi
done
if [ "$nbraces" -ne 2 ]; then
    echo "FAIL: expected 2 function bodies, extracted $nbraces" >&2
    exit 1
fi
ok "extraction is complete" "$nlines lines, 2 functions"
for token in VERIFY_RESULT VERIFY_WHY trust_dir openssl 'pkeyutl' sha256sum; do
    if grep -q "$token" "$work/fns.sh"; then ok "extracted body references $token" ""
    else bad "extracted body references $token" "absent -- the function is not the real one"; fi
done

# --- harness ---------------------------------------------------------------------------
trust="$work/trusted"
mkdir -p "$trust"
cp "$pub" "$trust/clay-release-ed25519.pub"

# A second, unrelated key that is NOT in the trusted keyring. Generated here rather than
# kept in the repository: an untrusted key in keys/ would eventually be trusted by accident,
# which is precisely the property under test.
openssl genpkey -algorithm ed25519 -out "$priv2" 2>/dev/null
openssl pkey -in "$priv2" -pubout -out "$work/untrusted.pub" 2>/dev/null

verify_of() {   # <pkg> -> prints "RESULT REASON"
    (
        trust_dir="$trust"
        VERIFY_RESULT=; VERIFY_WHY=
        . "$work/fns.sh"
        verify_package "$1"
        printf '%s %s\n' "$VERIFY_RESULT" "$VERIFY_WHY"
    )
}

# Build a real package with the real signer, so the positive case is the real artefact and
# not a hand-made approximation of one.
mkdir -p "$work/stage/usr/share/clay"
echo "genuine payload" > "$work/stage/usr/share/clay/data.txt"
bash "$project_root/scripts/mkpkg.sh" "$work/stage" clay-sigtest 1.0 "" \
     "$work/good.clay" >/dev/null 2>&1 \
    || { echo "FAIL: mkpkg.sh could not build the fixture package" >&2; exit 1; }
# mkpkg.sh writes good.clay.sig itself. An earlier version of this line was
#     cp "$work/good.clay" "$work/good.clay.sig"
# which COPIED THE PACKAGE OVER ITS OWN SIGNATURE -- source and destination differ only in
# the .sig suffix, so the cp was accepted silently. The positive case then reported REJECTED
# and the negative controls passed, and the obvious reading was "the verifier rejects
# everything". The real cause was a test bug that manufactured a failing positive.
#
# The two are now distinguished by construction: mkpkg.sh is the only thing that writes the
# .sig, and the size is asserted below. A 64-byte Ed25519 signature and a several-KiB xz
# archive are not confusable by size either.
[ -s "$work/good.clay.sig" ] || { echo "FAIL: mkpkg.sh produced no signature" >&2; exit 1; }
ssz=$(wc -c < "$work/good.clay.sig")
psz=$(wc -c < "$work/good.clay")
say "  fixture: package ${psz} bytes, signature ${ssz} bytes"
if [ "$ssz" -ge "$psz" ]; then
    echo "FAIL: the fixture signature is not smaller than the package; the .sig is not a signature" >&2
    exit 1
fi
# Independent confirmation that this really is a signature and not a copy of the package,
# before any verdict is read from it.
#
# A REAL FILE, not `<(printf ...)`. Process substitution hands openssl a pipe, and
# `pkeyutl -rawin` reads the message through a path it evidently cannot rewind; it fails on
# a pipe and succeeds on a seekable file with byte-identical content. Verified both ways
# here. Using it made this control report a false failure and would have made a reader
# suspect the whole signing scheme, when the only thing wrong was the harness.
printf 'clay-package-v1 %s' "$(sha256sum "$work/good.clay" | cut -d' ' -f1)" > "$work/fixture.msg"
if openssl pkeyutl -verify -pubin -inkey "$pub" -rawin \
        -in "$work/fixture.msg" -sigfile "$work/good.clay.sig" >/dev/null 2>&1; then
    ok "the fixture signature verifies against the project key directly" "openssl, outside the harness"
else
    bad "the fixture signature verifies against the project key directly" \
        "openssl rejected it -- every result below would be meaningless"
    exit 1
fi

echo
echo "== positive: a package signed by the trusted key is VERIFIED =="
r=$(verify_of "$work/good.clay"); rc=$?
if [ "${r%% *}" = VERIFIED ]; then ok "trusted signature is VERIFIED" "${r#* }"
else bad "trusted signature is VERIFIED" "$r"; fi
# The reason must NAME the key, so an operator can tell which key signed what.
if printf '%s' "$r" | grep -q 'clay-release-ed25519.pub'; then
    ok "the reason names the verifying key" ""
else
    bad "the reason names the verifying key" "$r"
fi

echo
echo "== negative 1: modified payload, manifest untouched =="
# The original defect's exact shape, and the reason the manifest is deliberately NOT
# modified: if the manifest is changed too, topo_order rejects the set and the failure is
# about ordering, which says nothing about authenticity.
cp "$work/good.clay" "$work/tampered-payload.clay"
printf '/* CLAY-TAMPER-MARKER: payload altered, manifest untouched */' >> "$work/tampered-payload.clay"
cp "$work/good.clay.sig" "$work/tampered-payload.clay.sig"
r=$(verify_of "$work/tampered-payload.clay")
if [ "${r%% *}" = REJECTED ]; then ok "modified payload is REJECTED" "${r#* }"
else bad "modified payload is REJECTED" "$r"; fi

echo
echo "== negative 2: modified manifest =="
# Rebuild the tar with a changed manifest and keep the old signature.
mkdir -p "$work/repack/.clay"
tar -xf "$work/good.clay" -C "$work/repack"
sed -i 's/^version: .*/version: 9.9.9-evil/' "$work/repack/.clay/manifest"
tar --sort=name --owner=0 --group=0 -cJf "$work/tampered-manifest.clay" -C "$work/repack" .
cp "$work/good.clay.sig" "$work/tampered-manifest.clay.sig"
r=$(verify_of "$work/tampered-manifest.clay")
if [ "${r%% *}" = REJECTED ]; then ok "modified manifest is REJECTED" "${r#* }"
else bad "modified manifest is REJECTED" "$r"; fi

echo
echo "== negative 3: invalid signature (random bytes in place of a real one) =="
cp "$work/good.clay" "$work/badsig.clay"
head -c 64 /dev/urandom > "$work/badsig.clay.sig"
r=$(verify_of "$work/badsig.clay")
if [ "${r%% *}" = REJECTED ]; then ok "a garbage signature is REJECTED" ""
else bad "a garbage signature is REJECTED" "$r"; fi

echo
echo "== negative 4: missing signature =="
cp "$work/good.clay" "$work/nosig.clay"
r=$(verify_of "$work/nosig.clay")
if [ "${r%% *}" = UNKNOWN ]; then ok "missing signature is UNKNOWN" "${r#* }"
else bad "missing signature is UNKNOWN" "$r"; fi
# UNKNOWN and not VERIFIED is the property that matters: absence must never be acceptance.
if [ "${r%% *}" != VERIFIED ]; then ok "a missing signature is never VERIFIED" ""
else bad "a missing signature is never VERIFIED" "$r"; fi

echo
echo "== negative 5: EMPTY signature is UNKNOWN, distinct from REJECTED =="
# An empty .sig is what an interrupted signing run leaves behind. Calling it REJECTED would
# blame the package for a tooling failure; calling it VERIFIED would be the defect.
cp "$work/good.clay" "$work/emptysig.clay"
: > "$work/emptysig.clay.sig"
r=$(verify_of "$work/emptysig.clay")
if [ "${r%% *}" = UNKNOWN ]; then ok "empty signature is UNKNOWN" "${r#* }"
else bad "empty signature is UNKNOWN" "$r"; fi

echo
echo "== negative 6: wrong signing key (a real signature from an untrusted key) =="
# This is the substantive case: the signature is VALID, the package is intact, and the only
# problem is that CLAY does not trust the signer. If this came out VERIFIED, the whole gate
# would be decorative.
cp "$work/good.clay" "$work/untrusted-signer.clay"
sigmsg="$work/untrusted.msg"
printf 'clay-package-v1 %s' "$(sha256sum "$work/untrusted-signer.clay" | cut -d' ' -f1)" > "$sigmsg"
openssl pkeyutl -sign -inkey "$priv2" -rawin -in "$sigmsg" \
        -out "$work/untrusted-signer.clay.sig" 2>/dev/null
# Prove the signature is genuinely good, or the test proves nothing: an invalid signature
# would also be REJECTED, and this control would pass for the wrong reason.
if openssl pkeyutl -verify -pubin -inkey "$work/untrusted.pub" -rawin -in "$sigmsg" \
        -sigfile "$work/untrusted-signer.clay.sig" >/dev/null 2>&1; then
    ok "the untrusted key's signature is genuinely valid" "control for the case below"
else
    bad "the untrusted key's signature is genuinely valid" "openssl rejected it -- control broken"
fi
r=$(verify_of "$work/untrusted-signer.clay")
if [ "${r%% *}" = REJECTED ]; then ok "untrusted signer is REJECTED" ""
else bad "untrusted signer is REJECTED" "$r"; fi

echo
echo "== negative 7: malformed signature (truncated) =="
cp "$work/good.clay" "$work/trunc.clay"
head -c 32 "$work/good.clay.sig" > "$work/trunc.clay.sig"
r=$(verify_of "$work/trunc.clay")
if [ "${r%% *}" = REJECTED ]; then ok "truncated signature is REJECTED" ""
else bad "truncated signature is REJECTED" "$r"; fi

echo
echo "== substitution: another package's signature on this package =="
cp "$work/good.clay" "$work/subst.clay"
cp "$work/good.clay.sig" "$work/subst.clay.sig"
mkdir -p "$work/stage2/usr/share/clay"
echo "a different package entirely" > "$work/stage2/usr/share/clay/other.txt"
bash "$project_root/scripts/mkpkg.sh" "$work/stage2" clay-other 2.0 "" \
     "$work/other.clay" >/dev/null 2>&1
# Give the substituted package the FIRST package's signature.
cp "$work/good.clay.sig" "$work/other.clay.sig"
r=$(verify_of "$work/other.clay")
if [ "${r%% *}" = REJECTED ]; then ok "a substituted signature is REJECTED" ""
else bad "a substituted signature is REJECTED" "$r"; fi

echo
echo "== the signed message is exactly what the docs say it is =="
# If the signed string gains a newline or a field, every existing signature becomes invalid
# and the failure looks like mass tampering. Assert the exact bytes.
expected='clay-package-v1 '"$(sha256sum "$work/good.clay" | cut -d' ' -f1)"
actual=$( (trust_dir="$trust"; . "$work/fns.sh"; sig_message_for "$work/good.clay") )
if [ "$actual" = "$expected" ]; then ok "the signed message is byte-exact" "no trailing newline"
else bad "the signed message is byte-exact" "got [$actual]"; fi

echo
echo "== the preflight SWEEP, not only verify_package() =="
# Everything above drives verify_package() alone. The B1 regression in 104b30a was in the
# sweep AROUND it: the loop incremented _n_verified before anything had assigned it, and
# under `set -u` the installer exited 1 on the first VERIFIED package, before partitioning,
# with no message. Every case above still passed. So the sweep block is extracted from the
# installer verbatim and run under the installer's own shell options.
sed -n '/^_n_verified=0; _n_rejected=0; _n_unknown=0$/,/^\[ "\$verify" -eq 0 \] && instlog "SIGOVERRIDE/p' \
    "$installer" > "$work/sweep-block.sh"
for token in '_n_verified=0' 'verify_package "$p"' 'die "REJECTED' 'die "UNVERIFIED' 'SIGSTATE ENABLED'; do
    if ! grep -qF -- "$token" "$work/sweep-block.sh"; then
        bad "extracted sweep contains $token" "absent -- refusing to test a stub"
        echo "FAIL: the sweep extraction is incomplete" >&2
        exit 1
    fi
done
ok "sweep block extracted from the installer" "$(wc -l < "$work/sweep-block.sh") lines"

sweep_of() {   # <packages_dir> [block-file] -> prints output; returns the sweep's exit status
    {
        echo 'set -eu; set -o pipefail'
        echo 'prog=clay-install'
        echo 'say()  { printf "%s\n" "$*"; }'
        echo 'warn() { printf "%s: warning: %s\n" "$prog" "$*" >&2; }'
        echo 'die()  { printf "%s: %s\n" "$prog" "$*" >&2; exit 1; }'
        echo 'instlog() { :; }'
        printf 'verify=1; verify_override=; trust_dir=%q; packages_dir=%q\n' "$trust" "$1"
        cat "$work/fns.sh" "${2:-$work/sweep-block.sh}"
        echo 'echo SWEEP-PASSED'
    } > "$work/sweep-run.sh"
    bash "$work/sweep-run.sh" 2>&1
}

mkdir -p "$work/sw-good" "$work/sw-bad" "$work/sw-unsigned"
for n in 1 2 3; do
    cp "$work/good.clay" "$work/sw-good/p$n.clay"; cp "$work/good.clay.sig" "$work/sw-good/p$n.clay.sig"
done
cp "$work/sw-good/"* "$work/sw-bad/"
cp "$work/tampered-payload.clay" "$work/tampered-payload.clay.sig" "$work/sw-bad/"
cp "$work/sw-good/"* "$work/sw-unsigned/"
cp "$work/good.clay" "$work/sw-unsigned/nosig.clay"

out=$(sweep_of "$work/sw-good"); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '3 package(s) VERIFIED' \
        && printf '%s' "$out" | grep -q SWEEP-PASSED; then
    ok "sweep over 3 signed packages completes" "3 VERIFIED, rc=0"
else
    bad "sweep over 3 signed packages completes" "rc=$rc: $(printf '%s' "$out" | tail -2)"
fi
out=$(sweep_of "$work/sw-bad"); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'REJECTED tampered-payload.clay' \
        && ! printf '%s' "$out" | grep -q SWEEP-PASSED; then
    ok "sweep stops on a tampered package" "rc=$rc, named"
else
    bad "sweep stops on a tampered package" "rc=$rc: $(printf '%s' "$out" | tail -2)"
fi
out=$(sweep_of "$work/sw-unsigned"); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'UNVERIFIED nosig.clay' \
        && ! printf '%s' "$out" | grep -q SWEEP-PASSED; then
    ok "sweep stops on an unsigned package" "rc=$rc, named"
else
    bad "sweep stops on an unsigned package" "rc=$rc: $(printf '%s' "$out" | tail -2)"
fi
# Negative control on the TEST: the same block without the counter initialisation is the
# 104b30a defect. If this arm does not fail, the cases above cannot detect it either.
grep -v '^_n_verified=0; _n_rejected=0; _n_unknown=0$' "$work/sweep-block.sh" > "$work/sweep-noinit.sh"
out=$(sweep_of "$work/sw-good" "$work/sweep-noinit.sh"); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'unbound variable'; then
    ok "control: sweep without counter init fails (the B1 defect)" "rc=$rc, so the arm above can fail"
else
    bad "control: sweep without counter init fails" "rc=$rc -- this test could not catch the B1 regression"
fi

echo
echo "== pkg-closure.sh agrees with the installer =="
# Two verifiers on the same bytes that disagree is a defect in one of them, and it would
# present as "the build passed and the install rejected all 144 packages".
# The fixture is named good.clay, so the assertion matches THAT name. The first version
# asserted on `clay-sigtest-1.0-x86_64.clay` -- the name the PACKAGE would have if built
# with the normal output convention -- and reported a FAIL on a run where pkg-closure had
# printed `SIG  OK good.clay`. A test that fails on the artefact being correct teaches
# nothing except that the test is wrong.
mkdir -p "$work/set"
cp "$work/good.clay" "$work/good.clay.sig" "$work/set/"
out=$(bash "$project_root/scripts/pkg-closure.sh" "$work/set" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "SIG  OK good.clay"; then
    ok "pkg-closure verifies the good package" ""
else
    bad "pkg-closure verifies the good package" "rc=$rc: $out"
fi

# And pkg-closure must REJECT a tampered package, not merely skip it.
#
# TAMPERED BY REPACKING, NOT BY APPENDING. Appending bytes to an xz stream makes the archive
# undecodable, so pkg-closure fails earlier with "has no .clay/manifest" -- a real failure,
# but the wrong one: it would still happen if the signature check were deleted outright.
# Repacking keeps the archive valid and the manifest intact, so the only thing wrong is the
# payload and only the signature check can catch it.
#
# The repack uses mkpkg's own layout: payload from the staging tree, then .clay from the
# work directory, as `tar -C stage . -C work .clay`. The first attempt used a single
# `-C dir .` over a directory that CONTAINED .clay, and tar reported
#     tar: .: file changed as we read it
#     tar: .clay: Cannot stat: No such file or directory
# then still exited 0, producing an archive with no .clay/manifest at all. So the fixture was
# malformed, and the "tampered package" case was silently testing "package with no manifest".
repack() {   # <src.clay> <dst.clay> [tamper-payload]
    _s="$1"; _d="$2"; _t="${3:-}"
    _r=$(mktemp -d "$work/repack.XXXXXX")
    mkdir -p "$_r/payload" "$_r/meta/.clay"
    # --exclude so the payload tree does not ALSO contain .clay/manifest. Without it the
    # repacked archive carries the manifest twice: once under ./ and once appended from the
    # meta tree, and pkg-closure reports "lists 4 files but tar holds 6 payload entries".
    # That is a correct complaint about a malformed fixture -- and it means the fixture, not
    # the tamper, is what the control arm would have been measuring.
    tar -xf "$_s" -C "$_r/payload" --exclude='./.clay' --exclude='.clay'
    tar -xf "$_s" -C "$_r/meta" .clay/manifest
    [ -n "$_t" ] && printf '%s' "$_t" >> "$_r/payload/usr/share/clay/data.txt"
    tar --sort=name --owner=0 --group=0 -cJf "$_d" \
        -C "$_r/payload" . -C "$_r/meta" .clay || return 1
    rm -rf "$_r"
}

if ! repack "$work/good.clay" "$work/set/tampered.clay" "tampered payload
"; then
    echo "FAIL: could not build the repacked fixture" >&2
    exit 1
fi
# The repacked archive must be a VALID package, or the case proves nothing. Checked by
# reading its manifest back, which is the same thing pkg-closure does first.
if ! tar -xOf "$work/set/tampered.clay" .clay/manifest 2>/dev/null | grep -q '^name: '; then
    echo "FAIL: the repacked fixture has no readable manifest -- it is malformed, not tampered" >&2
    exit 1
fi
cp "$work/good.clay.sig" "$work/set/tampered.clay.sig"
out=$(bash "$project_root/scripts/pkg-closure.sh" "$work/set" 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'signature does NOT verify'; then
    ok "pkg-closure rejects a tampered package whose archive is still valid" "rc=$rc"
else
    bad "pkg-closure rejects a tampered package with a valid archive" "rc=$rc: $out"
fi

# The control that makes the above mean something: the SAME repacked package, signed
# correctly, must be ACCEPTED. Otherwise "rejected" could just mean pkg-closure dislikes
# repacked archives.
mkdir -p "$work/set3"
repack "$work/good.clay" "$work/set3/tampered.clay" "tampered payload
" || { echo "FAIL: control repack failed" >&2; exit 1; }
printf 'clay-package-v1 %s' \
    "$(sha256sum "$work/set3/tampered.clay" | cut -d' ' -f1)" > "$work/m3"
openssl pkeyutl -sign -inkey "$priv" -rawin -in "$work/m3" \
        -out "$work/set3/tampered.clay.sig" 2>/dev/null
out=$(bash "$project_root/scripts/pkg-closure.sh" "$work/set3" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'SIG  OK tampered.clay'; then
    ok "control: the same repacked package, correctly signed, is ACCEPTED" \
       "so the rejection above is the signature, not the repack"
else
    bad "control: correctly signed repacked package is accepted" "rc=$rc: $out"
fi
# And a package with no signature at all is a build failure, not a warning.
mkdir -p "$work/set2"
cp "$work/good.clay" "$work/set2/"
out=$(bash "$project_root/scripts/pkg-closure.sh" "$work/set2" 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'no .sig file'; then
    ok "pkg-closure fails an unsigned package" "was a WARN, is now a FAIL"
else
    bad "pkg-closure fails an unsigned package" "rc=$rc: $out"
fi

echo
echo "== mkpkg.sh refuses to build unsigned =="
mkdir -p "$work/stage3"
mv "$priv" "$work/priv.hidden"
out=$(bash "$project_root/scripts/mkpkg.sh" "$work/stage3" clay-nosign 1.0 "" \
      "$work/nosign.clay" 2>&1); rc=$?
mv "$work/priv.hidden" "$priv"
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'refusing to build an unsigned'; then
    ok "mkpkg.sh fails when there is no key" "rc=$rc"
else
    bad "mkpkg.sh fails when there is no key" "rc=$rc: $out"
fi

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
echo "PACKAGE SIGNATURE GATE VERIFIED"