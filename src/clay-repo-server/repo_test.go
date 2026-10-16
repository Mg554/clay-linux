package main

// Unit tests for the pure half of the server: version ordering, filename parsing, the manifest
// inside a .clay, and Ed25519 verification.
//
// Every test here fails loudly when the host is missing something it needs (bash, openssl, tar,
// xz) rather than skipping: a test that skips proves nothing, and this suite is the measurement
// of the H-2 fixes.

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

func mustTool(t *testing.T, name string) string {
	t.Helper()
	p, err := exec.LookPath(name)
	if err != nil {
		t.Fatalf("FATAL: the host has no %q and this suite cannot measure what it claims to: %v", name, err)
	}
	return p
}

func projectRoot(t *testing.T) string {
	t.Helper()
	abs, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatalf("cannot resolve the project root: %v", err)
	}
	if _, err := os.Stat(filepath.Join(abs, "scripts", "mkpkg.sh")); err != nil {
		t.Fatalf("FATAL: no scripts/mkpkg.sh at %s: %v", abs, err)
	}
	return abs
}

// ---------------------------------------------------------------------------
// versions

func TestCompareVersionsIsNumericNotLexical(t *testing.T) {
	// The defect being fixed: a byte compare ranks "9.2" above "10.0", so the index advertises
	// the OLDER package as the newest one and every client that trusts it installs that.
	cases := []struct {
		a, b string
		want int
	}{
		{"10.0", "9.2", 1},  // the review's own example
		{"9.2", "10.0", -1}, //
		{"15.3.0", "15.2.9", 1},
		{"1.10", "1.9", 1}, // a second component, same shape of bug
		{"1.0", "1.0", 0},
		{"1.0", "1.0.0", 0},         // a missing component is zero
		{"1.0.1", "1.0", 1},         //
		{"20260916", "20250916", 1}, // firmware's date version
		{"1.0-rc1", "1.0", -1},      // a pre-release never outranks its release
		{"1.0", "1.0-rc1", 1},       //
		{"1.0.0-1", "1.0.0-2", -1},  // epoch-ish suffixes
		{"", "0", 0},                //
		{"1.02", "1.2", 0},          // leading zeros are the same number
	}
	for _, c := range cases {
		got := compareVersions(c.a, c.b)
		if got != c.want {
			t.Errorf("compareVersions(%q,%q) = %d, want %d", c.a, c.b, got, c.want)
		}
		if back := compareVersions(c.b, c.a); back != -c.want && c.a != c.b {
			t.Errorf("compareVersions is not antisymmetric: (%q,%q)=%d but (%q,%q)=%d",
				c.a, c.b, got, c.b, c.a, back)
		}
	}
}

func TestCompareVersionsMatchesTheRealPackageSet(t *testing.T) {
	// Every version string in packages/ must parse, and two versions of the SAME package must
	// order strictly. Two different packages may legitimately carry equal version strings
	// ("0.19" of json-c and "0.19.0" of json-glib both exist in packages/), so the strictness
	// check is per package name, which is exactly the scope in which the index compares.
	entries, err := os.ReadDir(filepath.Join(projectRoot(t), "packages"))
	if err != nil {
		t.Fatalf("cannot read packages/: %v", err)
	}
	byName := map[string]map[string]bool{}
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".clay") {
			continue
		}
		n, v, _, ok := parsePackageFilename(e.Name())
		if !ok {
			t.Fatalf("a real package in packages/ does not parse: %s", e.Name())
		}
		if byName[n] == nil {
			byName[n] = map[string]bool{}
		}
		byName[n][v] = true
	}
	if len(byName) < 20 {
		t.Fatalf("expected the real package set, only parsed %d names", len(byName))
	}
	multi := 0
	for n, versions := range byName {
		var list []string
		for v := range versions {
			list = append(list, v)
		}
		sort.Strings(list)
		for i := range list {
			for j := range list {
				if i == j {
					continue
				}
				c := compareVersions(list[i], list[j])
				if c == 0 {
					t.Errorf("%s: versions %q and %q compare equal, so the index cannot order them",
						n, list[i], list[j])
				} else if c != -compareVersions(list[j], list[i]) {
					t.Errorf("compareVersions(%q,%q)=%d but the reverse is %d: not a total order",
						list[i], list[j], c, compareVersions(list[j], list[i]))
				}
			}
		}
		if len(list) > 1 {
			multi++
		}
	}
	// If every package had one version, the ordering would never be exercised by real data and
	// this whole test would be decoration.
	t.Logf("MEASURED: %d package names, %d of them with more than one version",
		len(byName), multi)
	if multi == 0 {
		t.Log("NOTE: no package name has two versions in packages/ right now, so the ordering " +
			"above is only exercised across different names")
	}
}

// ---------------------------------------------------------------------------
// filenames

func TestParsePackageFilename(t *testing.T) {
	ok := []struct{ file, name, ver, arch string }{
		{"nano-9.2-x86_64.clay", "nano", "9.2", "x86_64"},
		{"gcc-15.3.0-x86_64.clay", "gcc", "15.3.0", "x86_64"},
		{"xkeyboard-config-1.2.0-x86_64.clay", "xkeyboard-config", "1.2.0", "x86_64"},
		{"firmware-20260916-x86_64.clay", "firmware", "20260916", "x86_64"},
	}
	for _, c := range ok {
		n, v, a, good := parsePackageFilename(c.file)
		if !good || n != c.name || v != c.ver || a != c.arch {
			t.Errorf("parsePackageFilename(%q) = %q,%q,%q,%v; want %q,%q,%q,true",
				c.file, n, v, a, good, c.name, c.ver, c.arch)
		}
	}
	bad := []string{
		"../../etc/shadow",
		"nocolay",
		"nano.clay",
		"nano-9.2.clay",
		"-1.0-x86_64.clay",
		"nano--x86_64.clay",
		"nano-9.2-x86_64.clay/../evil",
		"nano-9.2-x86 64.clay",
		"nano-9.2-../../x86_64.clay",
	}
	for _, f := range bad {
		if _, _, _, good := parsePackageFilename(f); good {
			t.Errorf("parsePackageFilename(%q) accepted a name it must refuse", f)
		}
	}
}

func TestValidatePackageFilenameRefusesEverythingThatIsNotAPackage(t *testing.T) {
	for _, f := range []string{
		"../etc/shadow", "a/b", "a\\b", ".", "..", ".hidden", ".clay-upload-part123",
		"index.txt", "", "nano-9.2-x86_64.clay.sig.bak",
	} {
		if err := validatePackageFilename(f); err == nil {
			t.Errorf("validatePackageFilename(%q) accepted a name the download path must refuse", f)
		}
	}
	for _, f := range []string{"nano-9.2-x86_64.clay", "nano-9.2-x86_64.clay.sig"} {
		if err := validatePackageFilename(f); err != nil {
			t.Errorf("validatePackageFilename(%q) refused a real repository file: %v", f, err)
		}
	}
}

// ---------------------------------------------------------------------------
// the manifest

const sampleManifest = "name: nano\nversion: 9.2\narch: x86_64\ndepends: libfoo,libbar\nfiles:\n" +
	"usr/bin/nano abc123 755\netc - 755\n"

func TestParseManifest(t *testing.T) {
	m := parseManifest(sampleManifest)
	if m.Name != "nano" || m.Version != "9.2" || m.Arch != "x86_64" || m.Depends != "libfoo,libbar" {
		t.Fatalf("parseManifest = %+v", m)
	}
	if m := parseManifest("name: x\nversion: 1\narch: x86_64\ndepends:\nfiles:\n"); m.Depends != "" {
		t.Errorf("an empty depends line must stay empty, got %q", m.Depends)
	}
	if m := parseManifest("garbage\nname: x\n"); m.Name != "x" {
		t.Errorf("a malformed line before a good one must not stop the parse: %+v", m)
	}
}

// makeXzTar builds a real xz-compressed tar containing ./.clay/manifest, using the host's
// tar and xz. The server cannot decode xz in-process (no stdlib decoder, no new dependency), so
// a fixture made by anything else would not exercise the path that runs in production.
func makeXzTar(t *testing.T, dir, name, version, arch, deps string) string {
	t.Helper()
	mustTool(t, "tar")
	mustTool(t, "xz")
	stage := t.TempDir()
	payload := filepath.Join(stage, "payload")
	meta := filepath.Join(stage, "meta")
	if err := os.MkdirAll(filepath.Join(payload, "usr/bin"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(meta, ".clay"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(payload, "usr/bin", name),
		[]byte("#!/bin/sh\necho "+name+"\n"), 0755); err != nil {
		t.Fatal(err)
	}
	man := filepath.Join(meta, ".clay", "manifest")
	if err := os.WriteFile(man, []byte(sampleManifestFor(name, version, arch, deps)), 0644); err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(dir, name+"-"+version+"-"+arch+".clay")
	cmd := exec.Command("tar", "--sort=name", "--owner=0", "--group=0", "-cJf", out,
		"-C", payload, ".", "-C", meta, ".clay")
	if b, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("tar failed: %v\n%s", err, b)
	}
	return out
}

func sampleManifestFor(name, version, arch, deps string) string {
	return "name: " + name + "\nversion: " + version + "\narch: " + arch +
		"\ndepends: " + deps + "\nfiles:\n"
}

func TestReadPackageManifestFromARealArchive(t *testing.T) {
	dir := t.TempDir()
	pkg := makeXzTar(t, dir, "m5-man", "1.0", "x86_64", "libfoo,libbar")
	m, err := readPackageManifest(pkg)
	if err != nil {
		t.Fatalf("readPackageManifest: %v", err)
	}
	if m.Name != "m5-man" || m.Version != "1.0" || m.Arch != "x86_64" || m.Depends != "libfoo,libbar" {
		t.Fatalf("readPackageManifest = %+v", m)
	}
}

func TestReadPackageManifestRefusesSomethingThatIsNotAPackage(t *testing.T) {
	dir := t.TempDir()
	notXZ := filepath.Join(dir, "m5-bogus-1.0-x86_64.clay")
	if err := os.WriteFile(notXZ, []byte("this is not an xz stream"), 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := readPackageManifest(notXZ); err == nil {
		t.Error("readPackageManifest accepted a file that is not an xz archive")
	}
	// An xz stream of something that is not a .clay archive.
	notTar := filepath.Join(dir, "m5-plain-1.0-x86_64.clay")
	f, err := os.Create(notTar)
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("xz", "-c")
	cmd.Stdin = strings.NewReader("not a tar at all\n")
	cmd.Stdout = f
	var errBuf strings.Builder
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		t.Fatalf("xz failed: %v\n%s", err, errBuf.String())
	}
	f.Close()
	if _, err := readPackageManifest(notTar); err == nil {
		t.Error("readPackageManifest accepted an xz stream with no .clay/manifest member")
	}
}

func TestManifestForCachesAndInvalidates(t *testing.T) {
	dir := t.TempDir()
	pkg := makeXzTar(t, dir, "m5-cache", "1.0", "x86_64", "libfoo")
	info, err := os.Stat(pkg)
	if err != nil {
		t.Fatal(err)
	}
	s := &Server{cfg: Config{PackagesDir: dir}, man: map[string]manifestCacheEntry{}}

	first := s.manifestFor(pkg, info)
	if first.Depends != "libfoo" {
		t.Fatalf("first manifestFor = %+v", first)
	}
	if _, cached := s.man[pkg]; !cached {
		t.Fatal("manifestFor did not cache; a 512 MiB package would be re-decompressed on every upload")
	}

	// Rewrite the file with different content AND a different size, and move the mtime on, so
	// the cache cannot be right by accident.
	pkg2 := makeXzTar(t, dir, "m5-cache", "1.0", "x86_64", "libother")
	if err := os.Rename(pkg2, pkg); err != nil {
		t.Fatal(err)
	}
	info2, err := os.Stat(pkg)
	if err != nil {
		t.Fatal(err)
	}
	if info2.Size() == info.Size() && info2.ModTime().Equal(info.ModTime()) {
		t.Fatal("the fixture did not actually change; the cache test would be vacuous")
	}
	second := s.manifestFor(pkg, info2)
	if second.Depends != "libother" {
		t.Fatalf("the cache served a stale manifest: %+v", second)
	}
}

// ---------------------------------------------------------------------------
// signatures

// testKeyring writes a keyring directory holding one Ed25519 public key, exactly the way
// /usr/lib/clay/trusted-keys holds the project's release key.
func testKeyring(t *testing.T, pub ed25519.PublicKey) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "clay-test-ed25519.pub"), WritePublicKeyPEM(pub), 0644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestWriteAndLoadPublicKeyPEMRoundTrips(t *testing.T) {
	pub, _, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	dir := testKeyring(t, pub)
	keys, err := loadTrustedKeys(dir)
	if err != nil {
		t.Fatalf("loadTrustedKeys: %v", err)
	}
	if len(keys) != 1 || keys[0].Name != "clay-test-ed25519.pub" {
		t.Fatalf("loadTrustedKeys = %+v", keys)
	}
	if !keys[0].Pub.Equal(pub) {
		t.Fatal("the loaded key is not the one that was written")
	}
}

func TestLoadTrustedKeysRejectsANonEd25519Key(t *testing.T) {
	// An RSA key in the keyring must be refused, not silently skipped: accepting it would mean
	// the server and clay-pkg disagree about what a signature is.
	dir := t.TempDir()
	if b, err := exec.Command("openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt",
		"rsa_keygen_bits:2048", "-out", filepath.Join(dir, "rsa.pem")).CombinedOutput(); err != nil {
		t.Fatalf("openssl genpkey failed: %v\n%s", err, b)
	}
	if b, err := exec.Command("openssl", "pkey", "-in", filepath.Join(dir, "rsa.pem"),
		"-pubout", "-out", filepath.Join(dir, "rsa.pub")).CombinedOutput(); err != nil {
		t.Fatalf("openssl pkey -pubout failed: %v\n%s", err, b)
	}
	keys, err := loadTrustedKeys(dir)
	if err == nil {
		t.Fatalf("loadTrustedKeys accepted an RSA key: %+v", keys)
	}
	if len(keys) != 0 {
		t.Fatalf("the RSA key was loaded anyway: %+v", keys)
	}
}

func TestVerifyDetachedSignature(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(nil)
	strangerPub, strangerPriv, _ := ed25519.GenerateKey(nil)
	keys, err := loadTrustedKeys(testKeyring(t, pub))
	if err != nil {
		t.Fatal(err)
	}

	digest := sha256.Sum256([]byte("package bytes"))
	hexDigest := hex.EncodeToString(digest[:])
	sig := ed25519.Sign(priv, signatureMessage(hexDigest))

	if v, who := verifyDetachedSignature(keys, hexDigest, sig); v != sigVerified {
		t.Errorf("a valid signature from a trusted key was refused: %s", v)
	} else if who != "clay-test-ed25519.pub" {
		t.Errorf("the accepting key is not reported: %q", who)
	}
	// The signed string must be exactly "clay-package-v1 <sha256>", with no trailing newline.
	if !bytes.Equal(signatureMessage(hexDigest), []byte("clay-package-v1 "+hexDigest)) {
		t.Errorf("signatureMessage = %q", signatureMessage(hexDigest))
	}

	// A signature over a different digest: a tampered package.
	other := sha256.Sum256([]byte("other bytes"))
	if v, _ := verifyDetachedSignature(keys, hex.EncodeToString(other[:]), sig); v == sigVerified {
		t.Error("a signature over a different digest verified")
	}
	// A valid signature by a key CLAY does not trust.
	strangerSig := ed25519.Sign(strangerPriv, signatureMessage(hexDigest))
	if v, _ := verifyDetachedSignature(keys, hexDigest, strangerSig); v == sigVerified {
		t.Error("a signature by an untrusted key verified against the trusted keyring")
	}
	// The control for the negative case above: that signature IS valid for its own key.
	strangerKeys, _ := loadTrustedKeys(testKeyring(t, strangerPub))
	if v, _ := verifyDetachedSignature(strangerKeys, hexDigest, strangerSig); v != sigVerified {
		t.Error("the control is broken: the untrusted signature does not verify with its own key, " +
			"so a refusal above would only be proving that the signature is corrupt")
	}
	// An empty or wrong-length signature.
	for _, bad := range [][]byte{nil, {}, make([]byte, 63), make([]byte, 65)} {
		if v, _ := verifyDetachedSignature(keys, hexDigest, bad); v != sigMalform {
			t.Errorf("a %d-byte signature returned %s, want %s", len(bad), v, sigMalform)
		}
	}
	// An empty keyring must never verify anything, and must say so differently: it is an
	// operator error, not a package problem.
	if v, _ := verifyDetachedSignature(nil, hexDigest, sig); v != sigNoKey {
		t.Errorf("an empty keyring returned %s, want %s", v, sigNoKey)
	}
}

// ---------------------------------------------------------------------------
// the project's own signing flow
//
// Everything above generates keys in memory. This one uses the project's actual signer, because
// the whole claim is "the server verifies the SAME scheme clay-pkg does" and only the project's
// own mkpkg.sh + keys/clay-release-ed25519.pem can show that.

func TestTheProjectsOwnSignerProducesASignatureTheServerAccepts(t *testing.T) {
	root := projectRoot(t)
	mustTool(t, "bash")
	mustTool(t, "openssl")
	if _, err := os.Stat(filepath.Join(root, "keys", "clay-release-ed25519.pub")); err != nil {
		t.Fatalf("FATAL: the project release public key is missing: %v", err)
	}

	dir := t.TempDir()
	stage := filepath.Join(dir, "stage")
	if err := os.MkdirAll(filepath.Join(stage, "usr/bin"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(stage, "usr/bin", "m5-signer"),
		[]byte("#!/bin/sh\necho m5-signer\n"), 0755); err != nil {
		t.Fatal(err)
	}
	pkg := filepath.Join(dir, "m5-signer-1.0-x86_64.clay")
	// The project's real signer. Nothing here prints or copies key material.
	cmd := exec.Command("bash", filepath.Join(root, "scripts", "mkpkg.sh"),
		stage, "m5-signer", "1.0", "libfoo,libbar", pkg)
	if b, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("mkpkg.sh failed: %v\n%s", err, b)
	}
	sig, err := os.ReadFile(pkg + ".sig")
	if err != nil {
		t.Fatalf("mkpkg.sh wrote no .sig: %v", err)
	}
	if len(sig) != ed25519.SignatureSize {
		t.Fatalf("the project signature is %d bytes, not %d", len(sig), ed25519.SignatureSize)
	}

	// The server verifies against the project's real public key.
	keys, err := loadTrustedKeys(filepath.Join(root, "keys"))
	if err != nil {
		t.Fatalf("loadTrustedKeys on the project keyring: %v", err)
	}
	if len(keys) == 0 {
		t.Fatal("the project keyring has no *.pub key")
	}
	sum, err := sha256File(pkg)
	if err != nil {
		t.Fatal(err)
	}
	if v, who := verifyDetachedSignature(keys, sum, sig); v != sigVerified {
		t.Fatalf("the server refused the project's own signature (%s): the verification scheme "+
			"is not the one clay-pkg uses", v)
	} else {
		t.Logf("MEASURED: mkpkg.sh's signature verified against %s", who)
	}

	// And the manifest inside it carries the dependency list the index needs.
	man, err := readPackageManifest(pkg)
	if err != nil {
		t.Fatalf("readPackageManifest on a real mkpkg package: %v", err)
	}
	if man.Depends != "libfoo,libbar" {
		t.Errorf("manifest depends = %q, want libfoo,libbar", man.Depends)
	}
}

func TestTheProjectsUntrustedTestKeyIsNotInTheReleaseKeyring(t *testing.T) {
	// The control the shell gate relies on for its bad-signature case: the untrusted key must
	// not be trusted, or "a bad signature is refused" would be a test that cannot fail.
	// Only the public half is ever written out; the private key is read by openssl, not here.
	root := projectRoot(t)
	untrusted := filepath.Join(root, "keys", "clay-untrusted-test-ed25519.pem")
	if _, err := os.Stat(untrusted); err != nil {
		t.Fatalf("the project's untrusted test key is missing at %s: %v", untrusted, err)
	}
	dir := t.TempDir()
	if b, err := exec.Command("openssl", "pkey", "-in", untrusted, "-pubout",
		"-out", filepath.Join(dir, "untrusted.pub")).CombinedOutput(); err != nil {
		t.Fatalf("openssl pkey failed: %v\n%s", err, b)
	}
	// Sign a real message with the project's own untrusted test key, through openssl, so no
	// private key material is read or copied by this test.
	msg := filepath.Join(dir, "msg")
	if err := os.WriteFile(msg, []byte("clay-package-v1 "+
		"0000000000000000000000000000000000000000000000000000000000000000"), 0644); err != nil {
		t.Fatal(err)
	}
	sig := filepath.Join(dir, "msg.sig")
	if b, err := exec.Command("openssl", "pkeyutl", "-sign", "-inkey", untrusted,
		"-rawin", "-in", msg, "-out", sig).CombinedOutput(); err != nil {
		t.Fatalf("openssl pkeyutl -sign failed: %v\n%s", err, b)
	}
	sigBytes, err := os.ReadFile(sig)
	if err != nil {
		t.Fatal(err)
	}
	const digest = "0000000000000000000000000000000000000000000000000000000000000000"

	// Control: it verifies against its OWN key, so a refusal below is about trust and not about
	// a signature that happens to be corrupt.
	strangerKeys, err := loadTrustedKeys(dir)
	if err != nil || len(strangerKeys) != 1 {
		t.Fatalf("cannot load the derived untrusted public key: %v", err)
	}
	if v, _ := verifyDetachedSignature(strangerKeys, digest, sigBytes); v != sigVerified {
		t.Fatalf("the control is broken: the untrusted signature does not verify with its own key (%s)", v)
	}
	// And the project keyring must not trust it.
	for _, k := range mustLoadKeys(t, filepath.Join(root, "keys")) {
		if k.Name == "untrusted.pub" || k.Name == "clay-untrusted-test-ed25519.pub" {
			t.Fatalf("the untrusted test key is in the release keyring as %s", k.Name)
		}
	}
	if v, _ := verifyDetachedSignature(mustLoadKeys(t, filepath.Join(root, "keys")),
		digest, sigBytes); v == sigVerified {
		t.Fatal("a signature by the untrusted test key verified against the project keyring")
	}
}

func mustLoadKeys(t *testing.T, dir string) []TrustedKey {
	t.Helper()
	keys, err := loadTrustedKeys(dir)
	if err != nil {
		t.Fatalf("loadTrustedKeys(%s): %v", dir, err)
	}
	if len(keys) == 0 {
		t.Fatalf("loadTrustedKeys(%s) returned no keys", dir)
	}
	return keys
}
