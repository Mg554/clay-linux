package main

// The pure half of the server: version ordering, package-filename parsing, the manifest that
// lives inside a .clay, and Ed25519 verification of a detached signature. Everything here is
// testable without a listener or a filesystem, which is why it is not in main.go.

import (
	"archive/tar"
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// ---------------------------------------------------------------------------
// versions

// compareVersions orders CLAY version strings NUMERICALLY, component by component.
//
// This is the review's H-2 "index quality" defect: the pre-M5 index compared versions with
// `ver > existing.Version`, a byte compare, which ranks "9.2" above "10.0" because '9' > '1'.
// The measured consequence is that a repository holding gcc-9.2.0 and gcc-10.0.0 advertises
// 9.2.0 as the newest gcc, and every client that trusts the index installs the wrong one.
//
// A component that is not a number sorts BELOW a numeric one, so a pre-release such as
// "1.0-rc1" cannot outrank "1.0". Two non-numeric components fall back to a byte compare so the
// ordering is total and therefore stable.
func compareVersions(a, b string) int {
	as := splitVersion(a)
	bs := splitVersion(b)
	n := len(as)
	if len(bs) > n {
		n = len(bs)
	}
	for i := 0; i < n; i++ {
		av, bv := versionComponent(as, i), versionComponent(bs, i)
		an, aerr := strconv.ParseUint(av, 10, 64)
		bn, berr := strconv.ParseUint(bv, 10, 64)
		switch {
		case aerr == nil && berr == nil:
			if an != bn {
				if an > bn {
					return 1
				}
				return -1
			}
		case aerr == nil:
			return 1 // a numeric component outranks a non-numeric one
		case berr == nil:
			return -1
		default:
			if av != bv {
				if av > bv {
					return 1
				}
				return -1
			}
		}
	}
	return 0
}

func splitVersion(v string) []string {
	v = strings.TrimSpace(v)
	if v == "" {
		return nil
	}
	// Both '.' and '-' separate ordered parts: "15.3.0" and "1.0-rc1".
	return strings.FieldsFunc(v, func(r rune) bool { return r == '.' || r == '-' })
}

func versionComponent(parts []string, i int) string {
	if i < len(parts) {
		return parts[i]
	}
	return "0" // a missing component is zero: 1.0 == 1.0.0
}

// ---------------------------------------------------------------------------
// package filenames

// parsePackageFilename splits "<name>-<version>-<arch>.clay". The name may contain hyphens
// (xkeyboard-config-1.2.0-x86_64.clay), so the version and arch are taken from the END, not by
// cutting on the first hyphen.
func parsePackageFilename(file string) (pkgName, version, arch string, ok bool) {
	if strings.ContainsAny(file, "/\\") || file != filepath.Base(file) {
		return "", "", "", false
	}
	if !strings.HasSuffix(file, ".clay") || strings.Contains(file, tempSuffix) {
		return "", "", "", false
	}
	base := strings.TrimSuffix(file, ".clay")
	parts := strings.Split(base, "-")
	if len(parts) < 3 {
		return "", "", "", false
	}
	arch = parts[len(parts)-1]
	version = parts[len(parts)-2]
	pkgName = strings.Join(parts[:len(parts)-2], "-")
	if !validName(pkgName) || !validVersion(version) || !validArch(arch) {
		return "", "", "", false
	}
	return pkgName, version, arch, true
}

// validatePackageFilename is the download-path check. Go ≥1.17 already applies
// filepath.Base to multipart.FileHeader.Filename, so traversal could not come through the
// upload path, but a DOWNLOAD URL is not a multipart form: "/packages/../../etc/shadow"
// arrives verbatim. This rejects anything that is not a plain repository filename, which also
// hides every upload temp file (they all start with '.').
func validatePackageFilename(name string) error {
	if name == "" || strings.ContainsAny(name, "/\\") || name != filepath.Base(name) ||
		name == "." || name == ".." {
		return fmt.Errorf("%q is not a plain repository filename", name)
	}
	if strings.HasPrefix(name, ".") {
		return fmt.Errorf("%q is not a repository file", name)
	}
	if strings.Contains(name, tempSuffix) {
		return fmt.Errorf("%q is an in-progress upload, not a repository file", name)
	}
	if !strings.HasSuffix(name, ".clay") && !strings.HasSuffix(name, ".sig") {
		return fmt.Errorf("%q is neither a .clay package nor a .sig signature", name)
	}
	return nil
}

func validName(s string) bool {
	if s == "" || len(s) > 128 {
		return false
	}
	for i, r := range s {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9':
		case (r == '-' || r == '_' || r == '+' || r == '.') && i > 0:
		default:
			return false
		}
	}
	return true
}

// validVersion accepts the version strings that actually exist in packages/. MEASURED: they are
// mostly numeric (9.2, 15.3.0, 20260916) but at least one is not — packages/cacerts-rolling-
// x86_64.clay — so a numeric-only rule would silently drop a real package from the index, which
// is a worse failure than an odd version string being ordered below a numeric one.
func validVersion(s string) bool {
	if s == "" || len(s) > 64 {
		return false
	}
	for i, r := range s {
		switch {
		case r >= '0' && r <= '9', r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z':
		case (r == '.' || r == '-' || r == '+') && i > 0:
		default:
			return false
		}
	}
	// Must not start or end with a separator: 1.0. and .1.0 are typos that would create two
	// names for one package.
	last := s[len(s)-1]
	return last != '.' && last != '-' && last != '+'
}

func validArch(s string) bool {
	if s == "" || len(s) > 32 {
		return false
	}
	for _, r := range s {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '_':
		default:
			return false
		}
	}
	return true
}

// ---------------------------------------------------------------------------
// the manifest inside a .clay

// xzMagic is the 6-byte header of an .xz stream. A .clay is `tar -cJf`, i.e. xz, so the magic is
// checked before exec'ing a decompressor: a file that is not xz gets a clear error instead of
// a confusing one from the decompressor.
var xzMagic = []byte{0xfd, '7', 'z', 'X', 'Z', 0x00}

// readPackageManifest extracts ./.clay/manifest from a .clay file.
//
// The cost is a full decompression of the package, and that is inherent: mkpkg.sh writes the
// payload first and .clay/manifest LAST (tar orders by the -C operands), and the manifest is the
// only place a dependency list exists — the filename carries name, version and arch and nothing
// else. MEASURED on packages/gcc-15.3.0-x86_64.clay: 395,648,400 bytes compressed decompress to
// 1,686,999,040 bytes and take 32.4 s. Server.manifestFor caches the result per file so that
// cost is paid once per package per server run rather than once per upload.
//
// xz is exec'd rather than implemented because Go's standard library has no xz decoder and the
// project may not take a new dependency. xz is already a CLAY package, and clay-pkg and
// clay-install both exec tar/xz/openssl, so this is the codebase's own idiom.
func readPackageManifest(path string) (Manifest, error) {
	f, err := os.Open(path)
	if err != nil {
		return Manifest{}, err
	}
	defer f.Close()

	var magic [6]byte
	if _, err := io.ReadFull(f, magic[:]); err != nil {
		return Manifest{}, fmt.Errorf("cannot read the header: %w", err)
	}
	if !bytes.Equal(magic[:], xzMagic) {
		return Manifest{}, errors.New("not an xz-compressed .clay archive")
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return Manifest{}, err
	}

	if _, err := exec.LookPath("xz"); err != nil {
		return Manifest{}, errors.New("xz is not installed, so the package manifest " +
			"(and therefore the dependency list) cannot be read")
	}
	// xz -dc decompresses to stdout. The process is killed as soon as the manifest has been
	// read, so the tail of a large archive is never decompressed.
	cmd := exec.Command("xz", "--decompress", "--stdout", path)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return Manifest{}, err
	}
	if err := cmd.Start(); err != nil {
		return Manifest{}, fmt.Errorf("cannot start xz: %w", err)
	}
	man, err := manifestFromTar(stdout)
	cmd.Process.Kill()
	cmd.Wait() // the xz exit status is meaningless once we have killed it
	if err != nil {
		if msg := strings.TrimSpace(stderr.String()); msg != "" {
			return Manifest{}, fmt.Errorf("%v (xz: %s)", err, msg)
		}
		return Manifest{}, err
	}
	return man, nil
}

func manifestFromTar(r io.Reader) (Manifest, error) {
	tr := tar.NewReader(r)
	for {
		h, err := tr.Next()
		if err == io.EOF {
			return Manifest{}, errors.New("the archive has no .clay/manifest member")
		}
		if err != nil {
			return Manifest{}, fmt.Errorf("cannot read the archive: %w", err)
		}
		if strings.TrimPrefix(h.Name, "./") != ".clay/manifest" {
			continue
		}
		if h.Size > maxManifestBytes {
			return Manifest{}, fmt.Errorf("manifest is %d bytes, over the %d byte limit",
				h.Size, maxManifestBytes)
		}
		b, err := io.ReadAll(io.LimitReader(tr, maxManifestBytes+1))
		if err != nil {
			return Manifest{}, err
		}
		if len(b) > maxManifestBytes {
			return Manifest{}, fmt.Errorf("manifest is larger than the %d byte limit", maxManifestBytes)
		}
		return parseManifest(string(b)), nil
	}
}

// parseManifest reads the four header lines mkpkg.sh writes. The per-file lines after "files:"
// are not parsed: the server never installs anything, and it has the signature over the whole
// package if it ever needs to know more.
func parseManifest(text string) Manifest {
	var m Manifest
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimRight(line, "\r")
		if line == "files:" {
			break
		}
		key, value, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		value = strings.TrimSpace(value)
		switch strings.TrimSpace(key) {
		case "name":
			m.Name = value
		case "version":
			m.Version = value
		case "arch":
			m.Arch = value
		case "depends":
			m.Depends = value
		}
	}
	return m
}

// manifestFor returns a package's manifest, caching it by (path, size, mtime). Size and mtime
// are what actually change when a package file changes, so the cache cannot serve a stale
// manifest for different bytes.
func (s *Server) manifestFor(path string, info os.FileInfo) Manifest {
	s.manMu.Lock()
	if e, ok := s.man[path]; ok && e.size == info.Size() && e.mtime.Equal(info.ModTime()) {
		s.manMu.Unlock()
		return e.man
	}
	s.manMu.Unlock()

	man, err := readPackageManifest(path)
	if err != nil {
		log.Printf("WARN: %s: %v -- index dependency list left empty for it",
			filepath.Base(path), err)
		man = Manifest{}
	}

	s.manMu.Lock()
	s.man[path] = manifestCacheEntry{size: info.Size(), mtime: info.ModTime(), man: man}
	s.manMu.Unlock()
	return man
}

// ---------------------------------------------------------------------------
// signatures

// TrustedKey is one entry of the keyring clay-pkg verifies against too.
type TrustedKey struct {
	Name string
	Pub  ed25519.PublicKey
}

// signatureVerdict is deliberately a string: it is what the 400 body says, and a caller must not
// be able to tell "signed by nobody we trust" from "the signature is corrupt" by accident.
type signatureVerdict string

const (
	sigVerified signatureVerdict = "verified"
	// sigNoKey is separate from sigBadKey on purpose: an empty keyring is an operator error
	// (the server refuses to start with one, but a keyring can be emptied afterwards) and it
	// has a different fix than a package signed by a stranger.
	sigNoKey  signatureVerdict = "no trusted key is available to verify it against"
	sigBadKey signatureVerdict = "its signature does not verify against any trusted key: " +
		"either the package was altered after signing, or it was signed by a key CLAY does not trust"
	sigMalform signatureVerdict = "its signature is empty or not a 64-byte Ed25519 signature"
)

// loadTrustedKeys reads every *.pub in the keyring. Only Ed25519 keys are accepted: the scheme
// mkpkg.sh signs with is Ed25519, and accepting other key types here would mean the server and
// the client disagree about what a signature is.
func loadTrustedKeys(dir string) ([]TrustedKey, error) {
	paths, err := filepath.Glob(filepath.Join(dir, "*.pub"))
	if err != nil {
		return nil, err
	}
	sort.Strings(paths)
	var keys []TrustedKey
	var firstErr error
	for _, p := range paths {
		k, err := loadPublicKeyFile(p)
		if err != nil {
			log.Printf("WARN: %s: %v", filepath.Base(p), err)
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		keys = append(keys, k)
	}
	return keys, firstErr
}

func loadPublicKeyFile(path string) (TrustedKey, error) {
	blob, err := os.ReadFile(path)
	if err != nil {
		return TrustedKey{}, err
	}
	blk, _ := pem.Decode(blob)
	if blk == nil {
		return TrustedKey{}, errors.New("not a PEM public key")
	}
	parsed, err := x509.ParsePKIXPublicKey(blk.Bytes)
	if err != nil {
		return TrustedKey{}, fmt.Errorf("not a PKIX public key: %w", err)
	}
	pub, ok := parsed.(ed25519.PublicKey)
	if !ok {
		return TrustedKey{}, fmt.Errorf("is a %T, not an Ed25519 key", parsed)
	}
	return TrustedKey{Name: filepath.Base(path), Pub: pub}, nil
}

func countTrustedKeys(dir string) (int, error) {
	paths, err := filepath.Glob(filepath.Join(dir, "*.pub"))
	if err != nil {
		return 0, err
	}
	return len(paths), nil
}

// signatureMessage is the exact byte string mkpkg.sh signs:
// "clay-package-v1 <sha256 of the .clay file>" with no trailing newline.
func signatureMessage(digest string) []byte {
	return []byte(sigMessagePrefix + digest)
}

// verifyDetachedSignature checks a signature over signatureMessage(digest) against every key in
// the keyring and returns which key accepted it.
func verifyDetachedSignature(keys []TrustedKey, digest string, sig []byte) (signatureVerdict, string) {
	if len(keys) == 0 {
		return sigNoKey, ""
	}
	if len(sig) != ed25519.SignatureSize {
		return sigMalform, ""
	}
	msg := signatureMessage(digest)
	for _, k := range keys {
		if ed25519.Verify(k.Pub, msg, sig) {
			return sigVerified, k.Name
		}
	}
	return sigBadKey, ""
}

// WritePublicKeyPEM is used by the tests and by anyone provisioning a keyring; it is the exact
// inverse of loadPublicKeyFile, and produces the same SubjectPublicKeyInfo PEM that
// `openssl pkey -pubout` writes.
func WritePublicKeyPEM(pub ed25519.PublicKey) []byte {
	der, err := x509.MarshalPKIXPublicKey(pub)
	if err != nil {
		return nil
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der})
}

func sha256File(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
